-- SPDX-License-Identifier: GPL-3.0-or-later
-- Automatic initial outward roads for NEWLY completed Towns settlements (#42).
--
-- A durable Towns completion head establishes the enable-time floor. Spatial
-- polling finds records above that floor; older and unsequenced records are baseline.
-- A restart cannot reconstruct road-job timing, so records already completed at
-- startup require a nearby player before work begins.
--
-- Accepted work is a bounded persisted list of settlement ids with the exits
-- already tried. Roads go one gate at a time through `policy.select` (which goes
-- through `policy.exits`, major gates only) and `service:start`, sharing the
-- single job slot. Pure: the clock, storage, players, Towns, policy and service
-- are injected.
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
auto.MAX_STARTS = 8          -- gate roads started per settlement
auto.MAX_TRANSIENT = 5       -- transient start failures tolerated per settlement
auto.RETRY_DELAY = 30        -- seconds before retrying after a transient failure
auto.QUIET = 300             -- seconds after ANY road job (manual, growth, outward) releases the shared slot
                             -- during which a newly seen town may have been caused by it (Towns completes in stages)
auto.CHAIN_RADIUS = 128      -- player distance required to start a settlement found during that time
local TOWNS_MAX = 32

-- Skip states that will not change by waiting (the store keeps these reservations).
local TERMINAL = {reserved = true, built = true, partial = true, minor = true, unsupported = true, tried = true}
local TRANSIENT = {busy = true, towns_unavailable = true, towns_unsupported = true, storage_failed = true,
    unsupported_world = true, growth_unavailable = true, towns_busy = true}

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
        "policy", "service", "slot_busy", "seed"}) do
        if ops[name] == nil then return err("invalid_config", "automatic outward dependency is missing: " .. name) end
    end
    local log = ops.log or function() end
    local self = {setting = ops.enabled == true}

    local doc, seen_set = nil, {}
    local unreadable = nil
    local dirty, last_flush = false, nil
    local current = nil            -- {settlement_id, exit_id, op_id}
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
        local entry = {id = settlement.id, center = {x = settlement.center.x, z = settlement.center.z}, tried = {}, starts = 0, transient = 0,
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

    local function collect(now)
        local status = ops.service:status()
        if status and status.op_id == current.op_id then return false end
        -- Another run may have started since this operation finished. Look up
        -- our exact operation, rather than that settlement's latest record.
        local latest = ops.service:operation(current.op_id)
        local entry = pending_entry(current.settlement_id)
        local cur = current
        current = nil
        local state = latest and latest.op_id == cur.op_id and latest.state or "unknown"
        local detail = {exit_id = cur.exit_id, op_id = cur.op_id, state = state,
            code = latest and latest.error and latest.error.code or nil}
        record_last({settlement_id = cur.settlement_id, outcome = "gate", exit_id = cur.exit_id, op_id = cur.op_id,
            state = state, code = detail.code})
        if state == "cancelled" and entry then
            -- An administrator cancelled it: stop this settlement rather than overrule that.
            finish_entry(entry, "cancelled", detail)
        else
            local ok, why = persist()
            if not ok then log("warning", "[roads] automatic outward state not saved: " .. tostring(why.reason)) end
        end
        return true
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
        if ops.slot_busy() then return end
        local players = positions()
        if #players == 0 then return end
        local entry
        for _, e in ipairs(doc.pending) do
            if player_near(players, e, e.chained and auto.CHAIN_RADIUS or auto.POLL_RADIUS) then entry = e; break end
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
        if entry.starts >= auto.MAX_STARTS then return finish_entry(entry, "limit", {}) end
        local seed = ops.seed()
        local chosen, choice_why = ops.policy.select({requester = {x = settlement.center.x, z = settlement.center.z},
            world_seed = seed, settlements = {settlement},
            exit = function(s, id) return ops.towns:exit(s, id) end,
            eligibility = function(sid, eid)
                if eid and entry.tried[eid] then return "tried" end
                return ops.service:eligibility(sid, eid)
            end})
        if not chosen then
            if choice_why.code == "no_target" and choice_why.exit_id then
                -- That gate has no usable target: do not pick it again.
                entry.tried[choice_why.exit_id] = true
                entry.starts = entry.starts + 1
                record_last({settlement_id = entry.id, outcome = "gate", exit_id = choice_why.exit_id, state = "no_target", code = choice_why.code})
                persist()
                return
            elseif choice_why.code == "no_usable_exit" or choice_why.code == "no_eligible_settlement" then
                -- Complete only when every untried gate is settled for good. Claimed,
                -- active, unreadable or unknown states may clear: wait, bounded.
                local blocked
                for _, item in ipairs(choice_why.skipped or {}) do
                    if not TERMINAL[item.state] then blocked = item end
                end
                for _, item in ipairs(choice_why.blocked or {}) do
                    if not TERMINAL[item.state] then blocked = item end
                end
                if not blocked then return finish_entry(entry, "complete", {code = choice_why.code}) end
                entry.transient = (entry.transient or 0) + 1
                retry_after = now + auto.RETRY_DELAY
                last_error = {code = "blocked", reason = "gate " .. tostring(blocked.exit_id or "(settlement)")
                    .. " is " .. tostring(blocked.state) .. "; waiting"}
                if entry.transient > auto.MAX_TRANSIENT then
                    return finish_entry(entry, "blocked", {code = "blocked", state = tostring(blocked.state),
                        exit_id = blocked.exit_id})
                end
                persist()
                return
            end
            retry_after = now + auto.RETRY_DELAY
            last_error = choice_why
            return
        end
        -- Persist the attempt before starting: a restart must not repeat this gate.
        entry.tried[chosen.exit_id] = true
        entry.starts = entry.starts + 1
        local saved, save_why = persist()
        if not saved then
            entry.tried[chosen.exit_id] = nil
            entry.starts = entry.starts - 1
            retry_after = now + auto.RETRY_DELAY
            last_error = save_why
            return
        end
        local started, start_why = ops.service:start({settlement_id = chosen.settlement_id, exit_id = chosen.exit_id,
            requester = "roads:auto", policy = chosen.policy, candidates = chosen.candidates})
        if started then
            current = {settlement_id = chosen.settlement_id, exit_id = chosen.exit_id, op_id = started.op_id}
            return
        end
        if TRANSIENT[start_why.code] then
            entry.tried[chosen.exit_id] = nil
            entry.starts = entry.starts - 1
            entry.transient = (entry.transient or 0) + 1
            retry_after = now + auto.RETRY_DELAY
            last_error = start_why
            if entry.transient > auto.MAX_TRANSIENT then
                return finish_entry(entry, "failed", {code = start_why.code, reason = start_why.reason})
            end
            persist()
        else
            -- Refused for this gate (reserved, claimed, invalid): it stays tried.
            record_last({settlement_id = entry.id, outcome = "gate", exit_id = chosen.exit_id, state = "refused",
                code = start_why.code})
            persist()
        end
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

    function self:status()
        local pending = {}
        for i, e in ipairs(doc.pending) do
            if i > 4 then break end
            local tried = 0
            for _ in pairs(e.tried) do tried = tried + 1 end
            pending[#pending + 1] = {settlement_id = e.id, starts = e.starts, tried = tried, chained = e.chained == true}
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
