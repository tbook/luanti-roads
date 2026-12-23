-- SPDX-License-Identifier: GPL-3.0-or-later
-- Exploration-driven village departures (#113). Every few seconds a couple of
-- connected players are sampled; a published village whose bell is near one is
-- queued, and once a second, while the shared job slot is free, at most one side
-- of one queued village is started as an ordinary outward operation. Villages that
-- were published long ago are treated the same way, so existing worlds backfill
-- when a player first nears them.
--
-- Durable state (`village_departures/v1`) records, per village, its axis and one
-- entry per side with the attempt count. The attempt is saved BEFORE the outward
-- service is asked to start, so a crash can never lead to a second try; the
-- outward store's per-exit reservation remains the authority against duplicate
-- roads. A side that failed with no writes is reported, not retried. An unreadable
-- document disables the feature and is never overwritten. Pure: the clock,
-- storage, players, villages, slot lookup and outward service are injected.
local auto = {}

auto.KEY = "village_departures/v1"
auto.SCHEMA = 1
auto.POLL_INTERVAL = 10   -- seconds between player polls
auto.POLL_PLAYERS = 2     -- players sampled per poll (round robin)
auto.STEP_INTERVAL = 1    -- seconds between start attempts
auto.QUERY_RADIUS = 64    -- village query radius around a player
auto.QUERY_LIMIT = 8
auto.NEAR = 48            -- horizontal distance from a player to a bell that activates the village
auto.MAX_VILLAGES = 4096  -- persisted villages (then new villages are ignored)
auto.MAX_DUE = 16         -- queued villages
auto.SETTLE = 300         -- seconds before a village with nothing to start is looked at again
auto.RETRY = 30           -- seconds before a transient problem is looked at again
auto.HOLD_BACKOFF = {30, 60, 120, 240, 300} -- seconds before a side is retried after a possible town site blocked it

local function finite(n) return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge end
local function count(t) local n = 0; for _ in pairs(t) do n = n + 1 end; return n end
local function copy(v)
    if type(v) ~= "table" then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local function short(text) text = tostring(text or ""); return #text > 200 and text:sub(1, 200) or text end
local function err(code, reason) return nil, {code = code, reason = reason} end

function auto.new(ops)
    if type(ops) ~= "table" then return err("invalid_config", "village departure options are required") end
    for _, name in ipairs({"now", "storage", "serialize", "deserialize", "connected", "sample", "villages",
        "service", "slots", "slot_busy", "departures"}) do
        if ops[name] == nil then return err("invalid_config", "village departure dependency is missing: " .. name) end
    end
    local departures, log = ops.departures, ops.log or function() end
    local self = {setting = ops.enabled == true}
    local doc, unreadable = nil, nil
    local due, queued, settled = {}, {}, {}
    local current, cursor = nil, 0
    local next_poll, next_step = 0, 0
    local last_error = nil
    local full_logged = false
    local holds = {}          -- village id -> consecutive waits for a possible town site (memory only)

    ------------------------------------------------------------ persistence
    local function valid_doc(d)
        if type(d) ~= "table" or d.schema ~= auto.SCHEMA or type(d.villages) ~= "table" or count(d.villages) > auto.MAX_VILLAGES then
            return false
        end
        for id, v in pairs(d.villages) do
            if type(id) ~= "string" or type(v) ~= "table" or (v.axis ~= nil and not departures.AXES[v.axis])
                or (v.override ~= nil and not departures.AXES[v.override]) or type(v.sides) ~= "table" then return false end
            for letter, side in pairs(v.sides) do
                if not departures.DIRS[letter] or type(side) ~= "table" or not finite(side.attempts)
                    or side.attempts < 0 or side.attempts > 1 or side.attempts ~= math.floor(side.attempts)
                    or (side.op_id ~= nil and type(side.op_id) ~= "string")
                    or (side.outcome ~= nil and type(side.outcome) ~= "string")
                    or (side.code ~= nil and type(side.code) ~= "string")
                    or (side.reason ~= nil and type(side.reason) ~= "string") then return false end
            end
        end
        return true
    end
    local function persist()
        local ok, text = pcall(ops.serialize, doc)
        if not ok or type(text) ~= "string" then return err("storage_failed", "cannot serialize the village departure state") end
        local set_ok, set_err = pcall(ops.storage.set, auto.KEY, text)
        if not set_ok then return err("storage_failed", "mod storage write failed: " .. tostring(set_err)) end
        local get_ok, back = pcall(ops.storage.get, auto.KEY)
        if not get_ok or back ~= text then return err("storage_failed", "village departure state read-back mismatch") end
        return true
    end
    do
        local ok, text = pcall(ops.storage.get, auto.KEY)
        if not ok then
            unreadable = "mod storage cannot be read"
        elseif text == nil or text == "" then
            doc = {schema = auto.SCHEMA, villages = {}}
        else
            local decoded_ok, decoded = pcall(ops.deserialize, text)
            if decoded_ok and valid_doc(decoded) then doc = decoded
            else unreadable = "stored village departure state is unreadable or has an unsupported schema" end
        end
        if unreadable then log("error", "[roads] village departures are disabled: " .. unreadable) end
    end

    ------------------------------------------------------------- activation
    local function enqueue(id)
        if queued[id] or #due >= auto.MAX_DUE or (settled[id] and settled[id] > ops.now()) then return end
        queued[id] = true; due[#due + 1] = id
    end
    local function drop(id, delay)
        queued[id] = nil
        for i, queued_id in ipairs(due) do if queued_id == id then table.remove(due, i); break end end
        settled[id] = ops.now() + (delay or auto.SETTLE)
    end

    local function poll()
        local names = ops.connected()
        if #names == 0 then return end
        for _ = 1, math.min(auto.POLL_PLAYERS, #names) do
            cursor = cursor % #names + 1
            local feet = ops.sample(names[cursor])
            local pos = feet and {x = math.floor(feet.x + 0.5), y = math.floor(feet.y + 0.5), z = math.floor(feet.z + 0.5)}
            if pos then
                local records, why = ops.villages:nearby(pos, auto.QUERY_RADIUS, auto.QUERY_LIMIT)
                if not records then
                    last_error = why
                else
                    for _, r in ipairs(records) do
                        local dx, dz = r.bell.x - pos.x, r.bell.z - pos.z
                        if dx * dx + dz * dz <= auto.NEAR * auto.NEAR then enqueue(r.id) end
                    end
                end
            end
        end
    end

    local function record_side(id, letter, fields)
        local village = doc.villages[id]
        if not village then return end
        local side = village.sides[letter] or {attempts = 1}
        for k, v in pairs(fields) do side[k] = v end
        village.sides[letter] = side
        local ok, why = persist()
        if not ok then log("warning", "[roads] village departure state not saved: " .. tostring(why.reason)) end
    end

    local function finished(id, letter, summary, give_back)
        if current and current.id == id and current.letter == letter then current = nil end
        local hold = summary.state == "failed" and type(summary.error) == "table" and type(summary.error.hold) == "table"
            and #summary.error.hold > 0 and summary.error.hold or nil
        if hold and give_back then
            -- A possible town site, not the road, made it fail with no writes: the
            -- attempt is given back and the village looked at again later.
            holds[id] = (holds[id] or 0) + 1
            local delay = auto.HOLD_BACKOFF[math.min(holds[id], #auto.HOLD_BACKOFF)]
            give_back()
            drop(id, delay)
            log("action", "[roads] village " .. id .. " departure " .. letter .. " is waiting for possible town site "
                .. table.concat(hold, ", ") .. " to clear; it will be tried again in " .. delay .. " s")
            return
        end
        holds[id] = nil
        record_side(id, letter, {outcome = tostring(summary.state),
            code = summary.error and summary.error.code and tostring(summary.error.code) or nil,
            reason = summary.error and short(summary.error.reason) or nil})
        if summary.state == "built" then
            log("action", "[roads] village " .. id .. " departure " .. letter .. " built")
        else
            log("warning", "[roads] village " .. id .. " departure " .. letter .. " " .. tostring(summary.state)
                .. (summary.error and (": " .. tostring(summary.error.code) .. ": " .. tostring(summary.error.reason)) or ""))
        end
    end

    local function start_side(id, record, letter, plan)
        local previous = doc.villages[id]
        local village = previous or {sides = {}}
        if not previous and count(doc.villages) >= auto.MAX_VILLAGES then
            if not full_logged then full_logged = true; log("warning", "[roads] village departure state is full; new villages are ignored") end
            return drop(id)
        end
        local before_axis, before_side = village.axis, village.sides[letter]
        village.axis = plan.axis
        village.sides[letter] = {attempts = 1}
        doc.villages[id] = village
        local saved, why = persist()
        if not saved then
            village.axis, village.sides[letter] = before_axis, before_side
            if not previous then doc.villages[id] = nil end
            last_error = why
            log("warning", "[roads] village departure not started, state not saved: " .. tostring(why.reason))
            return drop(id, auto.RETRY)
        end
        local d = departures.DIRS[letter]
        local start = departures.start_point(record, letter)
        local targets = {}
        for _, n in ipairs(departures.TARGETS) do targets[#targets + 1] = {x = start.x + d.x * n, z = start.z + d.z * n} end
        current = {id = id, letter = letter}
        local started, start_err = ops.service:start({settlement_id = departures.settlement_id(id), exit_id = letter,
            requester = "country_roads:village", policy = {version = 1, assigned = {x = d.x, z = d.z}}, candidates = targets,
            on_done = function(summary)
                finished(id, letter, summary, function()
                    village.sides[letter] = before_side
                    if next(village.sides) == nil and not previous then doc.villages[id] = nil end
                    local saved_back, back_why = persist()
                    if not saved_back then
                        log("warning", "[roads] village departure give-back not saved: " .. tostring(back_why.reason))
                    end
                end)
            end})
        if not started then
            current = nil
            if start_err and start_err.code == "busy" then
                -- Nothing was attempted: give the side back.
                village.sides[letter] = before_side
                if not previous and next(village.sides) == nil then doc.villages[id] = nil end
                local given_back, give_why = persist()
                if not given_back then
                    -- Storage still says attempted: keep memory the same so a restart cannot disagree.
                    village.sides[letter] = {attempts = 1}
                    doc.villages[id] = village
                    log("warning", "[roads] village departure give-back not saved: " .. tostring(give_why.reason))
                end
                return drop(id, 5)
            end
            record_side(id, letter, {outcome = "failed", code = tostring(start_err and start_err.code),
                reason = short(start_err and start_err.reason)})
            log("warning", "[roads] village " .. id .. " departure " .. letter .. " did not start: "
                .. tostring(start_err and start_err.code) .. ": " .. tostring(start_err and start_err.reason))
            return
        end
        record_side(id, letter, {op_id = started.op_id})
        log("action", "[roads] village " .. id .. " departure " .. letter .. " started (" .. tostring(started.op_id) .. ")")
    end

    local function process()
        if current or ops.slot_busy() or #due == 0 then return end
        local id = due[1]
        if not departures.usable_id(id) then return drop(id) end
        local record, why = ops.villages:get(id)
        if not record then last_error = why; return drop(id, auto.RETRY) end
        local used, info = ops.slots(id)
        if not used then last_error = info; return drop(id, auto.RETRY) end
        local claim_ids = {}
        for _, claim in ipairs(info.claims) do if departures.LIVE[claim.state] then claim_ids[#claim_ids + 1] = claim.id end end
        local village = doc.villages[id]
        -- A recorded axis wins; before the first departure an override (if any) stands in for axis_for.
        local axis = village and (village.axis or village.override)
        -- No axis saved yet: a village that Roads spawned itself leaves perpendicular to its arriving road (#227).
        if not axis and ops.axis_override then
            local ok, found = pcall(ops.axis_override, record)
            if ok and departures.AXES[found] then axis = found end
        end
        local plan = departures.plan_sides(record, axis, claim_ids)
        if used >= departures.MAX_ROADS then return drop(id) end
        for _, letter in ipairs(plan.sides) do
            local side = village and village.sides[letter]
            if not (side and side.attempts > 0) and not info.served[letter] then
                return start_side(id, record, letter, plan)
            end
        end
        drop(id)
    end

    function self:step()
        if not self.setting or unreadable then return end
        local now = ops.now()
        if now >= next_poll then next_poll = now + auto.POLL_INTERVAL; poll() end
        if now >= next_step then next_step = now + auto.STEP_INTERVAL; process() end
    end

    ----------------------------------------------------------------- status
    -- Everything a status command needs, as plain data. id selects one village.
    function self:status(id)
        local result = {setting = self.setting, unreadable = unreadable, villages = doc and count(doc.villages) or 0,
            queued = #due, current = copy(current), last_error = copy(last_error)}
        if id then
            local village = doc and doc.villages[id]
            result.id = id
            result.village = village and copy(village) or nil
            local used = ops.slots(id)
            result.used = used
            if village then
                local sid = departures.settlement_id(id)
                local live = ops.service:status(sid)
                for letter, side in pairs(result.village.sides) do
                    if side.op_id and not side.outcome and live and live.op_id == side.op_id then
                        side.live = tostring(live.state)
                    end
                end
            end
        elseif doc then
            local ids = {}
            for known in pairs(doc.villages) do ids[#ids + 1] = known end
            table.sort(ids)
            result.list = {}
            for i = 1, math.min(#ids, 10) do result.list[i] = {id = ids[i], village = copy(doc.villages[ids[i]])} end
        end
        return result
    end

    -- Give a village its departure axis ("EW" or "NS") before it has departed. Stored
    -- durably; ignored once the village's axis is recorded by its first departure.
    function self:set_axis(id, axis)
        if unreadable or not doc then return err("unreadable", "village departure state is unavailable") end
        if not departures.usable_id(id) then return err("invalid_village", "a village id is required") end
        if not departures.AXES[axis] then return err("invalid_axis", "axis must be EW or NS") end
        local previous = doc.villages[id]
        if not previous and count(doc.villages) >= auto.MAX_VILLAGES then
            return err("storage_full", "village departure state is full")
        end
        local village = previous or {sides = {}}
        local before = village.override
        village.override = axis
        doc.villages[id] = village
        local saved, why = persist()
        if not saved then
            village.override = before
            if not previous then doc.villages[id] = nil end
            return nil, why
        end
        return true
    end

    function self:unreadable() return unreadable end
    return self
end

return auto
