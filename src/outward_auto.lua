-- SPDX-License-Identifier: GPL-3.0-or-later
-- Automatic initial outward roads for NEWLY completed Towns settlements (#42).
--
-- A durable Towns completion head establishes the enable-time floor. Spatial
-- polling finds records above that floor; older and unsequenced records are baseline.
-- A restart cannot reconstruct road-job timing, so records already completed at
-- startup require a nearby player before work begins.
--
-- Accepted work is a bounded persisted list of settlement ids with the exits
-- already tried and a per-direction record `dirs` (#74). Each step builds the
-- cardinal plan (src/outward_cardinal.lua) from the settlement's exits, their
-- states, the store's operations and the attempts so far, then starts the next
-- direction's exit through `policy.select` (with the assigned direction, so a
-- differently facing exit turns outside the town) and `service:start`, sharing the
-- single job slot. A direction gets at most four attempts (its best exit, then up
-- to three fallbacks each excluding tried exits); extra gates stay available to the
-- manual command. The settlement completes when every direction is served,
-- uncertain, out of attempts or unavailable. A restart loses the running
-- operation; the first step afterwards looks at every direction still saved as
-- "started" (#243). One interrupted with no writes gives its attempt back (bounded by
-- the persisted per-settlement `restarts` count); anything that may have written stays
-- reserved. Each outward road logs one line with its outcome.
--
-- Local paths (#250): when the main phase ends (every direction served, uncertain, out of attempts or
-- unavailable) and `ops.paths` is given, the entry moves to a path phase (`phase = "paths"`, with
-- `paths = {tried, starts, last}`). Each leftover open exit then gets one local path through
-- `ops.paths.service`, one at a time through the same slot; `ops.paths.destinations` decides where it
-- leads (main road or building, with the fallback inside the one operation). An exit is saved as tried
-- before it starts; after a restart one that may have written is never tried again. Entries saved before
-- this phase have no `phase` and are in the main phase. Pure: the clock, storage,
-- players, Towns, policy, cardinal planner and services are injected.
local auto = {}

auto.KEY = "outward_auto/v1"
auto.SCHEMA = 1
auto.POLL_RADIUS = 512       -- same radius as /roads_outward
auto.POLL_INTERVAL = 10      -- seconds between poll rounds
auto.POLL_PLAYERS = 2        -- players polled per round (round robin)
auto.STEP_INTERVAL = 1       -- seconds between processing steps
auto.MAX_PLAYERS = 32        -- player positions read per step
auto.MAX_SEEN = 4096         -- persisted seen settlement ids (then detection stops)
auto.MAX_PENDING = 16        -- persisted accepted settlements
auto.MAX_STARTS = 16         -- gate roads started per settlement (four directions x four attempts)
auto.MAX_PATHS = 16          -- local paths started per settlement
auto.MAX_TRANSIENT = 5       -- transient start failures tolerated per settlement
auto.MAX_RESTARTS = 3        -- attempts per settlement given back after a restart interrupted them with no writes
auto.RETRY_DELAY = 30        -- seconds before retrying after a transient failure
auto.HOLD_BACKOFF = {30, 60, 120, 240, 300} -- seconds a settlement waits after a possible town site blocked a road
auto.QUIET = 300             -- seconds after ANY road job (growth, outward, departure) releases the shared slot
                             -- during which a newly seen town may have been caused by it (Towns completes in stages)
auto.CHAIN_RADIUS = 128      -- player distance required to start a settlement found during that time
local TOWNS_MAX = 32

-- Skip states that will not change by waiting (the store keeps these reservations).
local TERMINAL = {reserved = true, built = true, partial = true, minor = true, unsupported = true, tried = true}
local TRANSIENT = {busy = true, towns_unavailable = true, towns_unsupported = true, storage_failed = true,
    unsupported_world = true, growth_unavailable = true, towns_busy = true}

local VECTOR = {N = {x = 0, z = 1}, E = {x = 1, z = 0}, S = {x = 0, z = -1}, W = {x = -1, z = 0}}
local function VECTOR_LETTER(v)
    if type(v) ~= "table" then return nil end
    for L, c in pairs(VECTOR) do if c.x == v.x and c.z == v.z then return L end end
    return nil
end

local function err(code, reason)
    return nil, {code = code, reason = reason}
end
local function finite(n) return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge end
local function copy(v)
    if type(v) ~= "table" then return v end
    local r = {}
    for k, x in pairs(v) do r[k] = copy(x) end
    return r
end

function auto.new(ops)
    if type(ops) ~= "table" then return err("invalid_config", "automatic outward options are required") end
    for _, name in ipairs({"now", "time", "storage", "serialize", "deserialize", "connected", "sample", "towns",
        "policy", "service", "slot_busy", "seed", "cardinal"}) do
        if ops[name] == nil then return err("invalid_config", "automatic outward dependency is missing: " .. name) end
    end
    local log = ops.log or function() end
    local cardinal = ops.cardinal
    local self = {setting = ops.enabled == true}

    local doc, seen_set = nil, {}
    local unreadable = nil
    local dirty, last_flush = false, nil
    local current = nil            -- {settlement_id, exit_id, op_id, direction}
    local plans = {}               -- settlement id -> last per-direction summary (memory only)
    local held = {}                -- settlement id -> {count, until}: waiting for a possible town site (memory only)
    local logged_unsupported = {}  -- settlement id -> true: its unsupported exits were logged this session
    local retry_after, last_busy = 0, nil
    local next_step, next_poll = 0, 0
    local cursor = 0
    local counters = {polls = 0, accepted = 0, baseline = 0, deferred_full = 0, poll_errors = 0}
    local last_error = nil
    local startup_head, ready, head_error, sequence_error, head_uncertain = nil, false, false, false, false

    ------------------------------------------------------------ persistence
    local function new_doc()
        return {schema = auto.SCHEMA, paused = false, seen = {}, cells = {}, pending = {}, last = nil}
    end
    local function rebuild_sets()
        seen_set = {}
        for _, id in ipairs(doc.seen) do seen_set[id] = true end
    end
    local function valid_doc(d)
        if type(d) ~= "table" or d.schema ~= auto.SCHEMA or type(d.seen) ~= "table" or type(d.cells) ~= "table"
            or type(d.pending) ~= "table" then return false end
        for _, id in ipairs(d.seen) do if type(id) ~= "string" then return false end end
        for _, key in ipairs(d.cells) do if type(key) ~= "string" then return false end end
        for _, e in ipairs(d.pending) do
            if type(e) ~= "table" or type(e.id) ~= "string" or type(e.tried) ~= "table" then return false end
            -- `restarts` is absent in entries saved before restart recovery: it starts at zero.
            if e.restarts ~= nil and (not finite(e.restarts) or e.restarts < 0 or e.restarts ~= math.floor(e.restarts)
                or e.restarts > auto.MAX_RESTARTS) then return false end
            -- `phase` and `paths` are absent in entries saved before local paths: they are in the main phase.
            if e.phase ~= nil and e.phase ~= "paths" then return false end
            if e.paths ~= nil then
                local p = e.paths
                if type(p) ~= "table" or type(p.tried) ~= "table" or not finite(p.starts) or p.starts < 0
                    or p.starts ~= math.floor(p.starts) or p.starts > auto.MAX_PATHS
                    or (p.last ~= nil and (type(p.last) ~= "table" or type(p.last.exit_id) ~= "string"
                        or type(p.last.outcome) ~= "string")) then return false end
                for id, v in pairs(p.tried) do if type(id) ~= "string" or v ~= true then return false end end
            end
            if e.phase == "paths" and e.paths == nil then return false end
            -- `dirs` is absent in entries saved before cardinal roads: they start empty.
            if e.dirs ~= nil then
                if type(e.dirs) ~= "table" then return false end
                for L, d in pairs(e.dirs) do
                    if not VECTOR[L] or type(d) ~= "table" or not finite(d.attempts) or d.attempts < 0
                        or d.attempts ~= math.floor(d.attempts) or d.attempts > auto.MAX_STARTS
                        or (d.last_exit ~= nil and type(d.last_exit) ~= "string")
                        or (d.outcome ~= nil and type(d.outcome) ~= "string")
                        or (d.code ~= nil and type(d.code) ~= "string") then return false end
                end
            end
        end
        if d.floor ~= nil and (not finite(d.floor) or d.floor < 0 or d.floor ~= math.floor(d.floor)) then return false end
        if d.head ~= nil and (not finite(d.head) or d.head < 0 or d.head ~= math.floor(d.head)) then return false end
        if d.chain_through ~= nil and (not finite(d.chain_through) or d.chain_through < 0
            or d.chain_through ~= math.floor(d.chain_through) or not d.head or d.chain_through > d.head) then return false end
        if (d.floor == nil) ~= (d.head == nil) or (d.floor and d.head < d.floor) then return false end
        return true
    end
    local function persist()
        local ok, text = pcall(ops.serialize, doc)
        if not ok or type(text) ~= "string" then return err("storage_failed", "cannot serialize the automatic outward state") end
        local set_ok, set_err = pcall(ops.storage.set, auto.KEY, text)
        if not set_ok then return err("storage_failed", "mod storage write failed: " .. tostring(set_err)) end
        local get_ok, back = pcall(ops.storage.get, auto.KEY)
        if not get_ok or back ~= text then return err("storage_failed", "automatic outward state read-back mismatch") end
        dirty = false
        last_flush = ops.now()
        return true
    end
    local function flush_if_due(now)
        if dirty and (last_flush == nil or now - last_flush >= 30) then
            local ok, why = persist()
            if not ok then log("warning", "[roads] automatic outward state not saved: " .. tostring(why.reason)) end
        end
    end

    do
        local ok, text = pcall(ops.storage.get, auto.KEY)
        if not ok then
            unreadable = "mod storage cannot be read"
        elseif text == nil or text == "" then
            doc = new_doc()
            dirty = true
        else
            local parsed_ok, parsed = pcall(ops.deserialize, text)
            if parsed_ok and valid_doc(parsed) then
                doc = parsed
                for _, e in ipairs(doc.pending) do e.dirs = e.dirs or {} end
                rebuild_sets()
            else
                unreadable = "the stored automatic outward state is unreadable"
            end
        end
        if unreadable then
            doc = new_doc()
            log("error", "[roads] automatic outward roads disabled: " .. unreadable)
        end
    end

    -- A disabled startup ends the previous enable interval. Save that boundary
    -- immediately so re-enabling cannot accidentally reuse an old floor.
    if not self.setting or doc.paused then
        if not unreadable then
            doc.floor, doc.head, doc.chain_through, doc.cells = nil, nil, nil, {}
            dirty = true
            local ok, why = persist()
            if not ok then unreadable = why.reason end
        end
    end

    local function active()
        return self.setting and not doc.paused and not unreadable
    end
    function self:enabled() return active() and ready and not sequence_error end

    -- Every accepted observation is preceded by a saved, monotonic head. Failure
    -- leaves the detector and worker idle until the storage/API problem clears.
    local function sync_head()
        local head, why = ops.towns:completion_head()
        if head == nil then last_error = why; head_error = true; head_uncertain = true; ready = false; return false end
        if doc.head and head < doc.head then
            last_error = {code = "towns_head_rollback", reason = "Towns completion head moved backwards; restore matching world data or disable and re-enable automatic roads to rebaseline"}
            head_error = true; head_uncertain = true; ready = false; return false
        end
        local old_floor, old_head, old_chain = doc.floor, doc.head, doc.chain_through
        if doc.floor == nil then doc.floor = head end
        doc.head = head
        if old_head and head > old_head and (head_uncertain or current ~= nil or ops.slot_busy()
            or (last_busy ~= nil and ops.now() - last_busy < auto.QUIET)) then
            doc.chain_through = head
        end
        if old_floor ~= doc.floor or old_head ~= head or old_chain ~= doc.chain_through then
            local ok, save_why = persist()
            if not ok then
                doc.floor, doc.head, doc.chain_through = old_floor, old_head, old_chain
                last_error = save_why; head_error = true; head_uncertain = true; ready = false; return false
            end
        end
        if startup_head == nil then startup_head = head end
        ready = true
        head_uncertain = false
        if head_error then last_error = nil; head_error = false end
        return true
    end
    -- Establish the floor during initialization, before the first player poll.
    if active() then sync_head() end

    local function record_last(entry)
        entry.at = ops.time()
        doc.last = entry
        dirty = true
    end

    ------------------------------------------------------------ detection
    local function add_seen(id)
        if #doc.seen >= auto.MAX_SEEN then return false end
        doc.seen[#doc.seen + 1] = id
        seen_set[id] = true
        dirty = true
        return true
    end
    local function pending_entry(id)
        for _, e in ipairs(doc.pending) do if e.id == id then return e end end
    end

    -- A town first seen while any road job holds the shared slot, or within QUIET
    -- seconds after one did, may have been generated by that job's terrain loading.
    local function caused_by_roads(now)
        return current ~= nil or ops.slot_busy() or (last_busy ~= nil and now - last_busy < auto.QUIET)
    end

    local function accept(settlement, now, restart_discovered)
        if #doc.pending >= auto.MAX_PENDING or #doc.seen >= auto.MAX_SEEN then
            -- Leave it unseen: it is detected again while a player stays near.
            counters.deferred_full = counters.deferred_full + 1
            return false
        end
        local entry = {id = settlement.id, center = {x = settlement.center.x, z = settlement.center.z}, tried = {}, dirs = {}, starts = 0, transient = 0,
            chained = (restart_discovered or caused_by_roads(now)) or nil, since = ops.time()}
        doc.pending[#doc.pending + 1] = entry
        doc.seen[#doc.seen + 1] = settlement.id
        seen_set[settlement.id] = true
        local ok, why = persist()
        if not ok then
            doc.pending[#doc.pending] = nil
            doc.seen[#doc.seen] = nil
            seen_set[settlement.id] = nil
            last_error = why
            return false
        end
        counters.accepted = counters.accepted + 1
        log("action", "[roads] new completed settlement " .. settlement.id .. " queued for outward roads")
        return true
    end

    local function poll_player(pos, now)
        local list, info = ops.towns:scan({x = pos.x, z = pos.z}, auto.POLL_RADIUS, TOWNS_MAX)
        if not list then
            counters.poll_errors = counters.poll_errors + 1
            last_error = info
            return
        end
        counters.polls = counters.polls + 1
        for _, s in ipairs(list) do
            local seq = s.completion_seq
            if seq ~= nil and (not finite(seq) or seq ~= math.floor(seq) or seq < 1 or seq > doc.head) then
                last_error = {code = "towns_invalid_sequence", reason = "invalid completion sequence for " .. s.id}
                sequence_error = true
                return false
            end
        end
        for _, s in ipairs(list) do
            if not seen_set[s.id] then
                local seq = s.completion_seq
                if seq and seq > doc.floor then
                    accept(s, now, seq <= startup_head or (doc.chain_through and seq <= doc.chain_through))
                elseif add_seen(s.id) then
                    counters.baseline = counters.baseline + 1
                end
            end
        end
        return true
    end

    local function positions()
        local result = {}
        local names = ops.connected()
        for i = 1, math.min(#names, auto.MAX_PLAYERS) do
            local ok, pos = pcall(ops.sample, names[i])
            if ok and type(pos) == "table" and finite(pos.x) and finite(pos.z) then
                result[#result + 1] = {name = names[i], x = pos.x, z = pos.z}
            end
        end
        return result
    end

    local function poll(now)
        local players = positions()
        if #players == 0 then return end
        local n = math.min(auto.POLL_PLAYERS, #players)
        local all_valid = true
        for _ = 1, n do
            cursor = cursor % #players + 1
            if not poll_player(players[cursor], now) then all_valid = false end
        end
        if all_valid and sequence_error then last_error = nil; sequence_error = false end
    end

    ------------------------------------------------------------ work
    -- Removal is persisted first. If the save fails the entry stays pending with a
    -- `finishing` marker and is finished again before any other work, so a cancelled,
    -- dropped or complete settlement never starts another gate.
    local function finish_entry(entry, outcome, detail)
        entry.finishing = {outcome = outcome, detail = copy(detail or {})}
        local index
        for i, e in ipairs(doc.pending) do if e == entry then index = i; break end end
        if not index then return true end
        plans[entry.id] = nil
        logged_unsupported[entry.id] = nil
        local previous_last = doc.last
        table.remove(doc.pending, index)
        local last = {settlement_id = entry.id, outcome = outcome, starts = entry.starts, at = ops.time()}
        for k, v in pairs(detail or {}) do last[k] = v end
        doc.last = last
        local ok, why = persist()
        if not ok then
            table.insert(doc.pending, index, entry)
            doc.last = previous_last
            last_error = why
            retry_after = ops.now() + auto.RETRY_DELAY
            dirty = true
            log("warning", "[roads] automatic outward state not saved: " .. tostring(why.reason))
            return nil
        end
        return true
    end

    local function player_near(players, entry, radius)
        local c = entry.center
        for _, p in ipairs(players) do
            if (p.x - c.x) ^ 2 + (p.z - c.z) ^ 2 <= radius * radius then return true end
        end
        return false
    end

    -- One line per outward road: settlement, side, exit, outcome and reason.
    local function log_outcome(settlement_id, direction, exit_id, outcome, code, reason)
        local text = "[roads] outward road from " .. tostring(settlement_id) .. " side " .. tostring(direction or "?")
            .. " exit " .. tostring(exit_id) .. ": " .. tostring(outcome)
        if code or reason then
            text = text .. " (" .. tostring(code or "-") .. (reason and (": " .. tostring(reason):sub(1, 300)) or "") .. ")"
        end
        log(outcome == "built" and "action" or "warning", text)
    end

    local function collect(now)
        local svc = current.paths and ops.paths.service or ops.service
        local status = svc:status()
        if status and status.op_id == current.op_id then return false end
        -- Another run may have started since this operation finished. Look up
        -- our exact operation, rather than that settlement's latest record.
        local latest = svc:operation(current.op_id)
        local entry = pending_entry(current.settlement_id)
        local cur = current
        current = nil
        local state = latest and latest.op_id == cur.op_id and latest.state or "unknown"
        local detail = {exit_id = cur.exit_id, op_id = cur.op_id, state = state,
            code = latest and latest.error and latest.error.code or nil}
        record_last({settlement_id = cur.settlement_id, outcome = cur.paths and "path" or "gate", direction = cur.direction,
            exit_id = cur.exit_id, op_id = cur.op_id, state = state, code = detail.code})
        local last_path = entry and cur.paths and entry.paths and entry.paths.last
        if last_path and last_path.exit_id == cur.exit_id then last_path.outcome = state; last_path.code = detail.code end
        local d = entry and cur.direction and entry.dirs[cur.direction]
        local hold = latest and state == "failed" and type(latest.error) == "table" and type(latest.error.hold) == "table"
            and #latest.error.hold > 0 and latest.error.hold or nil
        if hold and entry and cur.direction and d and d.last_exit == cur.exit_id then
            -- A possible town site, not the road, made it fail with no writes: give
            -- the attempt back and try this settlement again later. The wait is
            -- session-only, grows with each repeat and never delays other settlements.
            entry.tried[cur.exit_id] = nil
            entry.starts = math.max(0, entry.starts - 1)
            entry.dirs[cur.direction] = cur.prior
            local wait = held[entry.id] or {count = 0}
            wait.count = wait.count + 1
            wait.after = ops.now() + auto.HOLD_BACKOFF[math.min(wait.count, #auto.HOLD_BACKOFF)]
            held[entry.id] = wait
            detail.hold = table.concat(hold, ", ")
            log("action", "[roads] outward road from " .. entry.id .. " " .. tostring(cur.exit_id) .. " is waiting for possible town site "
                .. detail.hold .. " to clear; it will be tried again in " .. math.floor(wait.after - ops.now()) .. " s")
            d = nil
        elseif entry then
            held[entry.id] = nil
        end
        -- A local path logs its own line (destination kind and outcome) from the outward service.
        if not detail.hold and not cur.paths then
            log_outcome(cur.settlement_id, cur.direction, cur.exit_id, state, detail.code, latest and latest.error and latest.error.reason)
        end
        if d and d.last_exit == cur.exit_id then d.outcome = state; d.code = detail.code end
        if state == "cancelled" and entry then
            -- An administrator cancelled it: stop this settlement rather than overrule that.
            finish_entry(entry, "cancelled", detail)
        else
            local ok, why = persist()
            if not ok then log("warning", "[roads] automatic outward state not saved: " .. tostring(why.reason)) end
        end
        return true
    end

    -- After a restart `current` is gone, yet a direction still saved as "started" had an
    -- operation in flight. Look at what the store says became of it. An operation that
    -- was interrupted with no writes (or never recorded) gives its attempt back, up to
    -- MAX_RESTARTS per settlement; the count is saved together with the give-back, before
    -- the exit is started again, so a hard crash during the retry still counts. Anything
    -- that may have written keeps its exit tried and reserved. Never builds anything.
    local function settle_restarted(entry, L, d)
        local exit_id = d.last_exit
        local status = ops.service:status(entry.id)
        local op = status and status.exit_id == exit_id and not status.active and status or nil
        local before = {tried = copy(entry.tried), dirs = copy(entry.dirs), starts = entry.starts, restarts = entry.restarts}
        local outcome, code, reason = "interrupted", "interrupted", nil
        if op and op.state ~= "interrupted" then
            -- It finished before the restart but was never collected.
            outcome, code, reason = op.state, op.error and op.error.code, op.error and op.error.reason
        elseif op and op.writes ~= "none" then
            reason = "the restart interrupted it with writes " .. tostring(op.writes) .. "; the exit stays reserved"
        elseif (entry.restarts or 0) >= auto.MAX_RESTARTS then
            reason = "the restart interrupted it with no writes, but the retry limit of " .. auto.MAX_RESTARTS
                .. " is reached; the exit stays tried"
        else
            entry.restarts = (entry.restarts or 0) + 1
            entry.tried[exit_id] = nil
            entry.starts = math.max(0, entry.starts - 1)
            d.attempts = math.max(0, d.attempts - 1)
            reason = "the restart interrupted it with no writes; the exit will be tried again (retry " .. entry.restarts
                .. " of " .. auto.MAX_RESTARTS .. ")"
        end
        d.outcome = outcome; d.code = code
        record_last({settlement_id = entry.id, outcome = "gate", direction = L, exit_id = exit_id, state = outcome, code = code})
        local ok, why = persist()
        if not ok then
            entry.tried, entry.dirs, entry.starts, entry.restarts = before.tried, before.dirs, before.starts, before.restarts
            retry_after = ops.now() + auto.RETRY_DELAY
            last_error = why
            log("warning", "[roads] automatic outward state not saved: " .. tostring(why.reason))
            return
        end
        log_outcome(entry.id, L, exit_id, outcome, code, reason)
    end
    -- The same for a local path started before the restart (the path phase): one that may have written is
    -- never tried again; one that wrote nothing is given back (within the same per-settlement bound).
    local function settle_path_restart(entry)
        local p = entry.paths
        local exit_id = p.last.exit_id
        local status = ops.paths.service:status(entry.id)
        local op = status and status.exit_id == exit_id and not status.active and status or nil
        local before = {tried = copy(p.tried), starts = p.starts, restarts = entry.restarts, last = copy(p.last)}
        local outcome, reason = "interrupted", nil
        if op and op.state ~= "interrupted" then
            outcome = op.state
        elseif op and op.writes ~= "none" then
            reason = "the restart interrupted it with writes " .. tostring(op.writes) .. "; the exit stays reserved"
        elseif (entry.restarts or 0) >= auto.MAX_RESTARTS then
            reason = "the restart interrupted it with no writes, but the retry limit is reached; the exit stays tried"
        else
            entry.restarts = (entry.restarts or 0) + 1
            p.tried[exit_id] = nil
            p.starts = math.max(0, p.starts - 1)
            reason = "the restart interrupted it with no writes; the exit will be tried again"
        end
        p.last.outcome = outcome
        record_last({settlement_id = entry.id, outcome = "path", exit_id = exit_id, state = outcome})
        local ok, why = persist()
        if not ok then
            p.tried, p.starts, entry.restarts, p.last = before.tried, before.starts, before.restarts, before.last
            retry_after = ops.now() + auto.RETRY_DELAY
            last_error = why
            log("warning", "[roads] automatic outward state not saved: " .. tostring(why.reason))
            return
        end
        log("warning", "[roads] local path from " .. entry.id .. " exit " .. exit_id .. ": " .. outcome
            .. (reason and (" (" .. reason .. ")") or ""))
    end
    local function settle_restarts()
        for _, entry in ipairs(doc.pending) do
            local p = entry.phase == "paths" and ops.paths and entry.paths
            if p and p.last and p.last.outcome == "started" then
                settle_path_restart(entry)
                return true
            end
        end
        for _, entry in ipairs(doc.pending) do
            for L, d in pairs(entry.dirs) do
                if d.outcome == "started" and type(d.last_exit) == "string" then
                    settle_restarted(entry, L, d)
                    return true
                end
            end
        end
        return false
    end

    -- Per-direction bookkeeping of one pending entry. entry.dirs[L] (L = N, E, S, W) is
    -- {attempts, last_exit, outcome, code}; it is saved before an exit is started, so a
    -- restart counts an interrupted attempt as already made.
    local function dir_of(entry, L)
        local d = entry.dirs[L]
        if not d then d = {attempts = 0}; entry.dirs[L] = d end
        return d
    end
    local function dirs_report(entry)
        local r = {}
        for L, d in pairs(entry.dirs) do
            r[L] = {status = "pending", code = d.code or d.outcome, exit_id = d.last_exit, attempts = d.attempts}
        end
        return r
    end
    -- The plan's per-direction verdicts in the compact form kept in status and `last`.
    local function plan_summary(entry, plan)
        local r = {}
        for _, L in ipairs(cardinal.ORDER) do
            local d = plan.directions[L]
            local item = {status = d.status, code = d.code, exit_id = d.exit_id, relation = d.relation,
                reason = d.reason, attempts = entry.dirs[L] and entry.dirs[L].attempts or 0}
            if d.status == "assigned" then item.code = "assigned" end
            r[L] = item
        end
        return r
    end

    -- Build the cardinal plan for one settlement from its current exits, per-exit
    -- eligibility, the store's operations and this entry's attempts. `skip` holds exits
    -- policy refused for this step. Returns {plan, summary, states} or nil, why.
    local function evaluate(entry, settlement, skip)
        local ids, seen = {}, {}
        for _, e in ipairs(settlement.exits or {}) do
            if type(e) == "table" and type(e.id) == "string" and not seen[e.id] then
                seen[e.id] = true; ids[#ids + 1] = e.id
            end
        end
        table.sort(ids)
        local served, served_why = ops.service:served(settlement.id)
        if not served then
            return nil, {transient = true, state = "unreadable", code = "blocked",
                reason = "the outward record of " .. settlement.id .. " cannot be read: " .. tostring(served_why and served_why.reason)}
        end
        local exits, states, operations, unsupported = {}, {}, {}, {}
        for _, id in ipairs(ids) do
            local desc, why = ops.towns:exit(settlement, id)
            if not desc then
                exits[#exits + 1] = {id = id, unsupported = type(why) == "table" and type(why.reason) == "string"
                    and why.reason ~= "" and why.reason or "unsupported exit"}
                unsupported[#unsupported + 1] = id .. " (" .. exits[#exits].unsupported .. ")"
            elseif not VECTOR_LETTER(desc.direction) or type(desc.anchor) ~= "table" then
                exits[#exits + 1] = {id = id, unsupported = "the exit has no cardinal direction or anchor"}
                unsupported[#unsupported + 1] = id .. " (" .. exits[#exits].unsupported .. ")"
            else
                exits[#exits + 1] = {id = id, source = desc.source, direction = desc.direction, anchor = desc.anchor}
                local state
                if skip[id] or entry.tried[id] then
                    state = "tried"
                else
                    local answer = ops.service:eligibility(settlement.id, id)
                    if answer == "open" then state = "open"
                    elseif answer == "reserved" then
                        -- Reserved exits serve no direction unless `served` says so.
                        operations[#operations + 1] = {id = "reserved/" .. id, exit_id = id, status = "built"}
                    elseif answer == "claimed" or answer == "active" or answer == "unreadable" then state = answer
                    else state = "unreadable" end
                end
                states[id] = state
            end
        end
        -- Once per settlement and session, say which exits are skipped as unsupported.
        if #unsupported > 0 and not logged_unsupported[settlement.id] then
            logged_unsupported[settlement.id] = true
            log("warning", "[roads] outward roads from " .. settlement.id .. " skip " .. #unsupported
                .. " unsupported exit(s): " .. table.concat(unsupported, "; "):sub(1, 600))
        end
        for L, v in pairs(served) do
            if type(v) == "table" and type(v.exit_id) == "string" then
                operations[#operations + 1] = {id = v.op_id, exit_id = v.exit_id, assigned = L,
                    status = v.status == "served" and "built" or "interrupted", writes_known = v.status == "served"}
            end
        end
        local attempts = {}
        for _, L in ipairs(cardinal.ORDER) do attempts[L] = entry.dirs[L] and entry.dirs[L].attempts or 0 end
        local plan, plan_why = cardinal.plan({center = {x = settlement.center.x, z = settlement.center.z},
            exits = exits, states = states, operations = operations, attempts = attempts})
        if not plan then return nil, plan_why end
        return {plan = plan, summary = plan_summary(entry, plan), states = states}
    end

    -- A direction waits on a claimed, active or unreadable exit. Bounded; then `blocked`.
    local function wait_for(entry, now, exit_id, state, directions, reason)
        entry.transient = (entry.transient or 0) + 1
        retry_after = now + auto.RETRY_DELAY
        last_error = {code = "blocked", reason = (reason or "an exit is blocked") .. "; waiting"}
        if entry.transient > auto.MAX_TRANSIENT then
            return finish_entry(entry, "blocked", {code = "blocked", state = tostring(state), exit_id = exit_id,
                directions = directions or dirs_report(entry)})
        end
        persist()
    end

    -- The path phase: one leftover open exit per step gets one local path (the service falls back from the
    -- main road to a building or the reverse inside the same operation). The exit is saved as tried first.
    local function path_step(entry, settlement, now)
        local p = entry.paths
        if not ops.paths then
            -- The setting was turned off since: finish as the main phase would.
            return finish_entry(entry, "complete", {directions = plans[entry.id]})
        end
        local ids = {}
        for _, e in ipairs(settlement.exits or {}) do
            if type(e) == "table" and type(e.id) == "string" and not p.tried[e.id] then ids[#ids + 1] = e.id end
        end
        table.sort(ids)
        if p.starts < auto.MAX_PATHS then
            for _, exit_id in ipairs(ids) do
                local desc = ops.towns:exit(settlement, exit_id)
                if desc and ops.paths.service:eligibility(settlement.id, exit_id) == "open" then
                    local candidates, why = ops.paths.destinations(settlement, desc)
                    p.tried[exit_id] = true
                    if not candidates then
                        log("action", "[roads] local path " .. settlement.id .. "/" .. exit_id .. ": skipped - " .. tostring(why))
                        persist()
                        return
                    end
                    p.starts = p.starts + 1
                    local prior = p.last
                    p.last = {exit_id = exit_id, outcome = "started"}
                    local function rollback() p.tried[exit_id] = nil; p.starts = p.starts - 1; p.last = prior end
                    local saved, save_why = persist()
                    if not saved then
                        rollback()
                        retry_after = now + auto.RETRY_DELAY
                        last_error = save_why
                        return
                    end
                    local started, start_why = ops.paths.service:start({settlement_id = settlement.id, exit_id = exit_id,
                        requester = "country_roads:auto", kind = "local_path", candidates = candidates})
                    if started then
                        current = {settlement_id = settlement.id, exit_id = exit_id, op_id = started.op_id, paths = true}
                        return
                    end
                    if TRANSIENT[start_why.code] then
                        rollback()
                        entry.transient = (entry.transient or 0) + 1
                        retry_after = now + auto.RETRY_DELAY
                        last_error = start_why
                        if entry.transient > auto.MAX_TRANSIENT then
                            return finish_entry(entry, "failed", {code = start_why.code, reason = start_why.reason})
                        end
                    else
                        p.last.outcome = "refused"; p.last.code = start_why.code
                        log("warning", "[roads] local path " .. settlement.id .. "/" .. exit_id .. ": refused ("
                            .. tostring(start_why.code) .. ": " .. tostring(start_why.reason):sub(1, 300) .. ")")
                    end
                    persist()
                    return
                end
            end
        end
        finish_entry(entry, "complete", {directions = plans[entry.id]})
    end

    local function work(now)
        if current then collect(now); return end
        if #doc.pending == 0 or now < retry_after then return end
        for _, e in ipairs(doc.pending) do
            if e.finishing then
                finish_entry(e, e.finishing.outcome, e.finishing.detail)
                return
            end
        end
        if settle_restarts() then return end
        if ops.slot_busy() then return end
        local players = positions()
        if #players == 0 then return end
        local entry
        for _, e in ipairs(doc.pending) do
            local wait = held[e.id]
            if not (wait and wait.after > now)
                and player_near(players, e, e.chained and auto.CHAIN_RADIUS or auto.POLL_RADIUS) then entry = e; break end
        end
        if not entry then return end
        local settlement, why = ops.towns:settlement(entry.id)
        if not settlement then
            if why and why.code == "ineligible_settlement" then
                return finish_entry(entry, "dropped", {code = why.code, reason = tostring(why.status)})
            end
            retry_after = now + auto.RETRY_DELAY
            last_error = why
            return
        end
        if entry.phase == "paths" then return path_step(entry, settlement, now) end
        local seed = ops.seed()
        -- An exit that policy refuses for the assigned direction is skipped for this
        -- step only, and the assignment is recomputed (bounded).
        local skip = {}
        for _ = 1, 64 do
            local ev, why = evaluate(entry, settlement, skip)
            if not ev then
                if why.transient then return wait_for(entry, now, nil, why.state, nil, why.reason) end
                retry_after = now + auto.RETRY_DELAY
                last_error = why
                return
            end
            local plan = ev.plan
            plans[entry.id] = ev.summary
            local L = plan.next_direction
            if not L then
                local blocked
                for _, letter in ipairs(cardinal.ORDER) do
                    local d = plan.directions[letter]
                    if d.status == "unavailable" and d.code == "blocked" then blocked = d; break end
                end
                if not blocked then
                    if ops.paths then
                        -- Every direction is settled: the leftover exits get local paths next.
                        entry.phase, entry.paths = "paths", {tried = {}, starts = 0}
                        local saved, save_why = persist()
                        if not saved then
                            entry.phase, entry.paths = nil, nil
                            retry_after = now + auto.RETRY_DELAY
                            last_error = save_why
                            return
                        end
                        log("action", "[roads] main roads of " .. entry.id .. " are finished; trying local paths from its other exits")
                        return
                    end
                    return finish_entry(entry, "complete", {directions = ev.summary})
                end
                local exit_id = blocked.exit_ids and blocked.exit_ids[1]
                return wait_for(entry, now, exit_id, ev.states[exit_id], ev.summary,
                    "gate " .. tostring(exit_id or "(settlement)") .. " is " .. tostring(ev.states[exit_id]))
            end
            -- Checked only when a direction still wants a start, so exactly MAX_STARTS starts
            -- with every direction settled reports "complete", not "limit".
            if entry.starts >= auto.MAX_STARTS then
                return finish_entry(entry, "limit", {directions = ev.summary})
            end
            local exit_id = plan.order[1].exit_id
            local chosen, choice_why = ops.policy.select({requester = {x = settlement.center.x, z = settlement.center.z},
                world_seed = seed, settlements = {settlement}, exit_id = exit_id, assigned = VECTOR[L],
                exit = function(s, id) return ops.towns:exit(s, id) end,
                eligibility = function(sid, eid)
                    if eid and entry.tried[eid] then return "tried" end
                    return ops.service:eligibility(sid, eid)
                end})
            if not chosen then
                local code = choice_why.code
                if code == "no_target" then
                    -- That exit has no usable target for this direction: it is tried and
                    -- the attempt is spent. The next step recomputes the fallback.
                    entry.tried[exit_id] = true
                    entry.starts = entry.starts + 1
                    local d = dir_of(entry, L)
                    d.attempts = d.attempts + 1; d.last_exit = exit_id; d.outcome = "no_target"; d.code = code
                    record_last({settlement_id = entry.id, outcome = "gate", direction = L, exit_id = exit_id,
                        state = "no_target", code = code})
                    log_outcome(entry.id, L, exit_id, "no_target", code, choice_why.reason)
                    persist()
                    return
                end
                local terminal = code == "opposite_direction"
                if code == "no_usable_exit" then
                    terminal = true
                    for _, item in ipairs(choice_why.skipped or {}) do
                        if not TERMINAL[item.state] then terminal = false end
                    end
                end
                if not terminal then
                    retry_after = now + auto.RETRY_DELAY
                    last_error = choice_why
                    return
                end
                skip[exit_id] = true
            else
                -- Persist the attempt before starting: a restart must not repeat this exit.
                local prior = copy(entry.dirs[L])
                entry.tried[chosen.exit_id] = true
                entry.starts = entry.starts + 1
                local d = dir_of(entry, L)
                d.attempts = d.attempts + 1; d.last_exit = chosen.exit_id; d.outcome = "started"; d.code = nil
                local function rollback()
                    entry.tried[chosen.exit_id] = nil
                    entry.starts = entry.starts - 1
                    entry.dirs[L] = prior
                end
                local saved, save_why = persist()
                if not saved then
                    rollback()
                    retry_after = now + auto.RETRY_DELAY
                    last_error = save_why
                    return
                end
                local started, start_why = ops.service:start({settlement_id = chosen.settlement_id, exit_id = chosen.exit_id,
                    requester = "country_roads:auto", policy = chosen.policy, candidates = chosen.candidates})
                if started then
                    current = {settlement_id = chosen.settlement_id, exit_id = chosen.exit_id, op_id = started.op_id,
                        direction = L, prior = prior}
                    return
                end
                if TRANSIENT[start_why.code] then
                    rollback()
                    entry.transient = (entry.transient or 0) + 1
                    retry_after = now + auto.RETRY_DELAY
                    last_error = start_why
                    if entry.transient > auto.MAX_TRANSIENT then
                        return finish_entry(entry, "failed", {code = start_why.code, reason = start_why.reason,
                            directions = ev.summary})
                    end
                    persist()
                else
                    -- Refused for this exit (reserved, claimed, invalid): it stays tried.
                    d.outcome = "refused"; d.code = start_why.code
                    record_last({settlement_id = entry.id, outcome = "gate", direction = L, exit_id = chosen.exit_id,
                        state = "refused", code = start_why.code})
                    log_outcome(entry.id, L, chosen.exit_id, "refused", start_why.code, start_why.reason)
                    persist()
                end
                return
            end
        end
        retry_after = now + auto.RETRY_DELAY
        last_error = {code = "work_failed", reason = "no exit could be assigned within the bounded recomputation"}
    end

    ------------------------------------------------------------ public
    -- One scheduling step; call from a globalstep. Work is throttled to STEP_INTERVAL.
    function self:step()
        local now = ops.now()
        if now < next_step then return end
        next_step = now + auto.STEP_INTERVAL
        if not active() then return end
        if current ~= nil or ops.slot_busy() then last_busy = now end
        if not sync_head() then return end
        if now >= next_poll then
            next_poll = now + auto.POLL_INTERVAL
            local ok, why = pcall(poll, now)
            if not ok then
                counters.poll_errors = counters.poll_errors + 1
                last_error = {code = "poll_failed", reason = tostring(why)}
            end
        end
        if not ready or sequence_error then return end
        local ok, why = pcall(work, now)
        if not ok then
            retry_after = now + auto.RETRY_DELAY
            last_error = {code = "work_failed", reason = tostring(why)}
            log("error", "[roads] automatic outward step failed: " .. tostring(why))
        end
        flush_if_due(now)
    end

    -- Administrative switch. Disabling clears the floor for a fresh enable interval.
    function self:set_paused(paused)
        if unreadable then return err("unreadable", unreadable) end
        paused = paused == true
        if doc.paused == paused then return true end
        local old = copy(doc)
        doc.paused = paused
        doc.floor, doc.head, doc.chain_through, doc.cells = nil, nil, nil, {}
        dirty = true
        local ok, why = persist()
        if not ok then doc = old; rebuild_sets(); unreadable = why.reason; return nil, why end
        ready, startup_head = false, nil
        if not paused and self.setting then sync_head() end
        return true
    end

    -- True while automatic main roads for this settlement are still queued and the automation is running
    -- (a leftover entry while automatic roads are off or paused does not count). Used by /roads_outward paths.
    function self:is_pending(settlement_id)
        return active() and pending_entry(settlement_id) ~= nil
    end

    function self:status()
        local pending = {}
        for i, e in ipairs(doc.pending) do
            if i > 4 then break end
            local tried = 0
            for _ in pairs(e.tried) do tried = tried + 1 end
            local directions = copy(plans[e.id] or dirs_report(e))
            for L, d in pairs(e.dirs) do
                if directions[L] then directions[L].attempts = d.attempts; directions[L].outcome = d.outcome end
            end
            local paths
            if e.phase == "paths" then
                paths = {tried = 0, last = copy(e.paths.last)}
                for _ in pairs(e.paths.tried) do paths.tried = paths.tried + 1 end
            end
            pending[#pending + 1] = {settlement_id = e.id, starts = e.starts, tried = tried, chained = e.chained == true,
                directions = directions, paths = paths}
        end
        return {setting = self.setting, paused = doc.paused == true, enabled = active() and ready and not sequence_error, unreadable = unreadable,
            completion_floor = doc.floor, completion_head = doc.head,
            seen = #doc.seen, max_seen = auto.MAX_SEEN, cells = #doc.cells,
            pending = #doc.pending, max_pending = auto.MAX_PENDING, pending_list = pending,
            current = copy(current), last = copy(doc.last), last_error = copy(last_error),
            polls = counters.polls, accepted = counters.accepted, baseline = counters.baseline,
            deferred_full = counters.deferred_full, poll_errors = counters.poll_errors}
    end

    return self
end

return auto
