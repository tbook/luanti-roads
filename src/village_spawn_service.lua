-- SPDX-License-Identifier: GPL-3.0-or-later
-- Village spawn service (#227, design in docs/village_spawn.md). Given a road end it
-- tries to build a Living Villages village "somewhere near" it, once: the attempt is
-- saved before any world write and is never retried, and every failure just leaves
-- the road a dead end. One job at a time holds the shared Roads job slot from the
-- emerge through the placement call. Everything outside this file is injected, so it
-- runs under plain Lua 5.1.
--
-- ops (all required unless marked optional):
--   store         village_spawn_store instance      sites   village_spawn_sites module
--   jobs          job slot (hold/release)           terrain living_villages.terrain
--   settlements   {create_site_plan, paths, place_schematics, schematic_table}
--   pseudo_random(seed) -> PseudoRandom             towns_writer() -> nil when idle
--   road_columns(rect, limit) as growth:road_columns   protected_runs(columns, rect)
--   emerge(minp, maxp, done)  calls done() once the area is loaded
--   villages_nearby(pos, radius, limit) -> records or nil
--   after(seconds, fn), log(level, message)
--   gate(road_end) -> true, or false plus a reason   optional (#228 spacing)
local service = {}

local QUEUE_MAX = 8
local SLOT_RETRY_SECONDS = 5
local SLOT_RETRIES = 24
local EMERGE_TIMEOUT = 120
local WRITER_POLL = 2
local WRITER_WAIT = 180
local COLUMN_LIMIT = 16384
local PUBLISH_POLLS = {5, 30, 120}   -- seconds after placement

function service.new(ops)
    local sites, store = ops.sites, ops.store
    local queue, running = {}, nil
    local self = {QUEUE_MAX = QUEUE_MAX}

    local function log(level, message) pcall(ops.log, level, "[roads] village spawn " .. message) end

    local function emerge(minp, maxp, done)
        local finished = false
        local function finish(ok) if not finished then finished = true; done(ok) end end
        ops.emerge(minp, maxp, function() finish(true) end)
        ops.after(EMERGE_TIMEOUT, function() finish(false) end)
    end

    ------------------------------------------------------------ publication
    local function same(a, b) return a and b and a.x == b.x and a.y == b.y and a.z == b.z end
    local function watch(key, origin)
        local function poll(i, elapsed)
            local e = store:get(key)
            if not e or e.state ~= "pending" then return end
            local ok, records = pcall(ops.villages_nearby, origin, 16, 5)
            if ok and type(records) == "table" then
                for _, r in ipairs(records) do
                    if same(r.tower_origin, origin) then
                        local done, why = store:update(key, "published", {village_id = r.id})
                        if done then log("action", key .. " published as " .. tostring(r.id))
                        else log("warning", key .. " publication not saved: " .. tostring(why and why.reason)) end
                        return
                    end
                end
            end
            local nxt = PUBLISH_POLLS[i + 1]
            if not nxt then return log("warning", key .. " is still pending: no Living Villages record yet") end
            ops.after(nxt - elapsed, function() poll(i + 1, nxt) end)
        end
        ops.after(PUBLISH_POLLS[1], function() local ok, e = pcall(poll, 1, PUBLISH_POLLS[1]); if not ok then log("warning", "poll failed: " .. tostring(e)) end end)
    end

    -- After a restart, attempts left pending are looked for again.
    function self:resume()
        for _, key in ipairs(store:keys("pending")) do
            local e = store:get(key)
            if e and e.tower_origin then watch(key, e.tower_origin) end
        end
    end

    ------------------------------------------------------------------- job
    local pump
    local function release(job)
        if job.token then ops.jobs:release(job.token); job.token = nil end
        if running == job then running = nil end
        ops.after(1, pump)
    end
    local function fail(job, code, reason)
        if job.over then return end
        job.over = true
        local ok, saved, why = pcall(store.update, store, job.key, "failed", {code = code, reason = reason})
        if not ok or not saved then log("warning", job.key .. " failure not saved: " .. tostring(ok and why and why.reason or saved)) end
        log("action", job.key .. " failed: " .. code .. (reason and (" (" .. reason .. ")") or ""))
        release(job)
    end
    local function safe(job, fn)
        return function(...)
            if job.over then return end
            local args = {...}
            local ok, e = pcall(function() return fn(unpack(args)) end)
            if not ok then fail(job, "error", tostring(e)) end
        end
    end

    local function build(job, kept, tower)
        local st, tr = ops.settlements, ops.terrain
        local origin = {x = tower.pos.x, y = tower.pos.y, z = tower.pos.z}
        local saved, why = store:update(job.key, "building", {centre = origin, tower_origin = origin})
        if not saved then return fail(job, "storage_failed", why and why.reason) end
        local ok, result, reason = pcall(tr.terraform, kept, job.pr, {schematic_table = st.schematic_table, protected = job.runs})
        if not ok or not result then return fail(job, "terraform_failed", tostring(ok and reason or result)) end
        local pok, perr = pcall(function() st.paths(kept); st.place_schematics(kept, job.pr) end)
        if not pok then return fail(job, "place_failed", tostring(perr)) end
        local done, dwhy = store:update(job.key, "pending")
        if not done then log("warning", job.key .. " pending not saved: " .. tostring(dwhy and dwhy.reason)) end
        job.over = true
        log("action", job.key .. " placed " .. #kept .. " buildings at " .. origin.x .. "," .. origin.y .. "," .. origin.z)
        release(job)
        if done then watch(job.key, origin) end
    end

    local function try(job, i)
        local cand = job.cands[i]
        if not cand then return fail(job, "no_site", job.reasons[1] or "no candidate produced a village") end
        local function skip(reason) job.reasons[#job.reasons + 1] = reason; return try(job, i + 1) end
        local cols, cwhy = ops.road_columns(sites.read_rect(cand), COLUMN_LIMIT)
        if not cols then return fail(job, "road_unreadable", tostring(cwhy)) end
        local minp, maxp = sites.plan_box(cand)
        local ok, plan = pcall(ops.settlements.create_site_plan, maxp, minp, job.pr)
        if not ok then return skip("plan error " .. tostring(plan)) end
        if not plan then return skip("no site at " .. cand.x .. "," .. cand.z) end
        local kept, _, tower_dropped = sites.filter(plan, ops.settlements.schematic_table, cols)
        local tower = sites.belltower(kept)
        if tower_dropped or not tower then return skip("belltower too close to the road at " .. cand.x .. "," .. cand.z) end
        local vok, vol = pcall(ops.terrain.volume, kept, ops.settlements.schematic_table, {})
        if not vok or not vol then return skip("no volume " .. tostring(vol)) end
        emerge(vol.minp, vol.maxp, safe(job, function(loaded)
            if not loaded then return fail(job, "emerge_timeout", "village volume") end
            local rect = {x1 = vol.minp.x, z1 = vol.minp.z, x2 = vol.maxp.x, z2 = vol.maxp.z}
            local vcols, vwhy = ops.road_columns(rect, COLUMN_LIMIT)
            if not vcols then return fail(job, "road_unreadable", tostring(vwhy)) end
            job.runs = ops.protected_runs(vcols, rect)
            build(job, kept, tower)
        end))
    end

    local function wait_writer(job, waited, cont)
        local ok, busy = pcall(ops.towns_writer)
        if not ok then return fail(job, "towns_error", tostring(busy)) end
        if not busy then return cont() end
        if waited >= WRITER_WAIT then return fail(job, "towns_busy", "Towns was still writing") end
        ops.after(WRITER_POLL, safe(job, function() wait_writer(job, waited + WRITER_POLL, cont) end))
    end

    local function planning(job)
        local minp, maxp = sites.emerge_box(job.road_end, job.cands)
        emerge(minp, maxp, safe(job, function(loaded)
            if not loaded then return fail(job, "emerge_timeout", "planning box") end
            wait_writer(job, 0, function()
                if ops.gate then
                    local gok, allowed, reason = pcall(ops.gate, job.road_end)
                    if not gok then return fail(job, "gate_error", tostring(allowed)) end
                    if not allowed then return fail(job, "gate", tostring(reason or "refused")) end
                end
                job.pr = ops.pseudo_random(sites.seed(job.key))
                try(job, 1)
            end)
        end))
    end

    local function acquire(job, attempt)
        local token = ops.jobs:hold({kind = "village_spawn",
            cancel = function() return nil, {code = "busy", reason = "a village is being built"} end,
            status = function() return {kind = "village_spawn"} end})
        if token then job.token = token; return planning(job) end
        if attempt >= SLOT_RETRIES then return fail(job, "slot_busy", "the road job slot stayed busy") end
        ops.after(SLOT_RETRY_SECONDS, safe(job, function() acquire(job, attempt + 1) end))
    end

    local function start(job)
        local e = job.road_end
        local saved, why = store:begin(job.key, {kind = e.kind, road_end = e.pos, heading = e.heading,
            axis = sites.axis_for_heading(e.heading), centre = job.cands[1]})
        if not saved then
            log("warning", job.key .. " not started: " .. tostring(why and why.reason))
            return release(job)
        end
        acquire(job, 1)
    end

    pump = function()
        if running or #queue == 0 then return end
        running = table.remove(queue, 1)
        local job = running
        local ok, e = pcall(start, job)
        if not ok then fail(job, "error", tostring(e)) end
    end

    ---------------------------------------------------------------- public
    local function err(code, reason) return nil, {code = code, reason = reason} end
    local function whole(n) return type(n) == "number" and n == math.floor(n) end

    -- road_end = {road_id, revision, kind = "stopped"|"terminal", pos, heading}.
    function self:request(road_end)
        if store:unreadable() then return err("disabled", "the village spawn record is unreadable") end
        local r = road_end
        if type(r) ~= "table" or type(r.road_id) ~= "string" or r.road_id == "" or not whole(r.revision)
            or (r.kind ~= "stopped" and r.kind ~= "terminal") or type(r.pos) ~= "table"
            or not (whole(r.pos.x) and whole(r.pos.y) and whole(r.pos.z)) then
            return err("invalid_request", "a road end needs road_id, revision, kind, pos and heading")
        end
        local cands = sites.candidates(r)
        if not cands then return err("invalid_request", "the road end needs a heading") end
        local key = sites.key(r.road_id, r.revision)
        if store:get(key) then return err("exists", "this road end was already attempted") end
        for _, q in ipairs(queue) do if q.key == key then return err("exists", "this road end is already queued") end end
        if running and running.key == key then return err("exists", "this road end is already queued") end
        if #queue >= QUEUE_MAX then
            log("action", key .. " skipped: queue full")
            return err("queue_full", "too many village spawns are waiting")
        end
        queue[#queue + 1] = {key = key, road_end = r, cands = cands, reasons = {}}
        ops.after(1, pump)
        return true
    end
    function self:pending() return #queue + (running and 1 or 0) end
    return self
end

return service
