-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside building service (#197, part of #170). A just-built growth leg is queued
-- here; the service picks a building, sites it beside the leg, reads the ground and
-- the Living Villages volume, and then in one synchronous step records the intent,
-- terraforms and places. Everything outside this file is injected, so it runs under
-- plain Lua 5.1. Any problem skips the building; none of it can touch the road.
--
-- ops (all required unless marked optional):
--   catalog        array from roadside_catalog.load
--   sites          roadside_sites module        store     roadside_store instance
--   place          roadside_place module        modpath, place_engine   as place.place takes
--   terrain        living_villages.terrain      jobs      job slot (hold/release)
--   load_record(segment_id) -> segment record   road_columns(rect, limit) as growth:road_columns
--   settlements_nearby(pos, radius) -> true, false, or nil when unreadable
--   players() -> array of {x, y, z}
--   emerge(minp, maxp, done)   calls done() once the area is loaded
--   get_node(pos), is_protected(pos), classify(node, has_metadata)
--   after(seconds, fn), log(level, message)
--   residents(beds, staffed) -> count   optional (#199, #214): spawns villagers after a
--     successful place; staffed is nil unless the entry has resident_beds
--   spacing_min, spacing_max   optional gate constants
local service = {}
local pick = dofile((debug.getinfo(1, 'S').source:match('^@(.*)[/\\]') or '.') .. '/roadside_catalog.lua').pick

local QUEUE_MAX = 8
local SLOT_RETRY_SECONDS = 5
local SLOT_RETRIES = 6
local STAGE1_TIMEOUT = 30
local STAGE2_TIMEOUT = 120
local SCAN_BELOW, SCAN_ABOVE = 8, 8

function service.new(ops)
    local sites, store, catalog = ops.sites, ops.store, ops.catalog
    local C = setmetatable({SPACING_MIN = ops.spacing_min, SPACING_MAX = ops.spacing_max}, {__index = sites.CONSTANTS})
    if not C.SPACING_MIN then C.SPACING_MIN = sites.CONSTANTS.SPACING_MIN end
    if not C.SPACING_MAX then C.SPACING_MAX = sites.CONSTANTS.SPACING_MAX end
    local self = {}
    local queue, running = {}, false

    local function log(level, message) pcall(ops.log, level, "[roads] roadside " .. message) end

    -- Emerge with a timeout: done(true) once loaded, done(false) when the timer wins.
    local function emerge(minp, maxp, seconds, done)
        local finished = false
        local function finish(ok) if not finished then finished = true; done(ok) end end
        ops.emerge(minp, maxp, function() finish(true) end)
        ops.after(seconds, function() finish(false) end)
    end

    local function ground_column(road_y)
        return function(x, z)
            for y = road_y + SCAN_ABOVE, road_y - SCAN_BELOW, -1 do
                local node = ops.get_node({x = x, y = y, z = z})
                if node.name == "ignore" then return nil end
                if node.name ~= "air" then return y, ops.classify(node, false) end
            end
            return nil
        end
    end
    local function protected_at(x, y, z) return ops.is_protected({x = x, y = y, z = z}) end
    local function connected_players() local ok, list = pcall(ops.players); return ok and list or {} end

    local function plan_for(entry, cand, ground)
        return {{name = entry.id, pos = {x = cand.rect.x1, y = ground, z = cand.rect.z1}, rotat = tostring(cand.rotation),
                surface_mat = "mcl_core:dirt_with_grass"}},
            {{name = entry.id, hwidth = entry.size.x, hdepth = entry.size.z, hheight = entry.size.y}}
    end

    -- The synchronous write step. Returns the outcome text for the log line.
    local function write(job, attempt, finish)
        local token, why = ops.jobs:hold({kind = "roadside",
            cancel = function() return nil, {code = "busy", reason = "a roadside building is being placed"} end,
            status = function() return {kind = "roadside"} end})
        if not token then
            if attempt >= SLOT_RETRIES then return finish("slot busy") end
            return ops.after(SLOT_RETRY_SECONDS, function() job.safe(function() write(job, attempt + 1, finish) end) end)
        end
        local entry, cand, ground = job.entry, job.cand, job.ground
        local outcome, intent, box, beds
        -- World positions of the beds this building staffs, or nil when it has no resident_beds.
        local function staffed_beds(pos)
            if not entry.resident_beds then return nil end
            local out = {}
            for _, o in ipairs(entry.resident_beds) do
                local p = ops.place.rotate_offset(entry.size, o, cand.rotation)
                out[#out + 1] = {x = pos.x + p.x, y = pos.y + p.y, z = pos.z + p.z}
            end
            return out
        end
        local function run()
            -- Quick recheck: nobody close, road unchanged, ground as read.
            local reject = sites.reject_reason(cand, ops.road_columns, connected_players(), C)
            if reject then outcome = "skipped: " .. reject; return end
            local g, gwhy = sites.check_site(cand, cand.road_y, ground_column(cand.road_y), protected_at)
            if g ~= ground then outcome = "skipped: " .. tostring(gwhy or "ground changed"); return end
            -- Roads may have grown into the real volume during its emerge: read them again.
            local cols, cwhy = ops.road_columns(job.real_rect, C.ROAD_COLUMN_LIMIT)
            if not cols then outcome = "skipped: " .. (cwhy == "budget" and "road_budget" or "road_unreadable"); return end
            for _, c in ipairs(cols) do
                if c.kind ~= "road" then outcome = "skipped: non_plain_road"; return end
            end
            job.runs = sites.protected_runs(cols, job.real_rect)
            local pos = {x = cand.rect.x1, y = ground, z = cand.rect.z1}
            local rec, berr = store:begin({id = "roadside:" .. job.segment_id, pos = pos, rect = cand.rect, rotation = cand.rotation,
                asset = entry.id, segment_id = job.segment_id, road_id = job.road_id})
            if not rec then outcome = "skipped: store " .. tostring(berr and (berr.code or berr.reason) or berr); return end
            intent = rec.id
            local plan, schematics = plan_for(entry, cand, ground)
            local ok, result = pcall(ops.terrain.terraform, plan, nil, {schematic_table = schematics, protected = job.runs})
            if not ok or not result then outcome = "uncertain: terraform " .. tostring(result); return end
            local pok, placed, res = pcall(ops.place.place, entry, pos, cand.rotation, ops.modpath, ops.place_engine)
            if not pok or not placed then outcome = "uncertain: place " .. tostring(pok and res or placed); return end
            box, beds = res.box, 0
            -- Residents are best effort: a spawn error keeps the building placed.
            if ops.residents then
                local rok, spawned = pcall(function() return ops.residents(res.beds, staffed_beds(pos)) end)
                if rok then beds = tonumber(spawned) or 0
                else log("warning", "residents failed: " .. tostring(spawned)) end
            end
        end
        local called, err = pcall(run)
        if not called then outcome = "uncertain: error " .. tostring(err) end
        if intent then
            local marked, done = pcall(function()
                if outcome then
                    store:mark_uncertain(intent)
                elseif store:mark_placed(intent, {residents = beds, box = box}) then
                    outcome = "placed"
                else
                    outcome = "uncertain: mark_placed failed"
                    store:mark_uncertain(intent)
                end
            end)
            if not marked then outcome = "uncertain: mark error " .. tostring(done) end
        end
        ops.jobs:release(token)
        finish(outcome)
    end

    -- Stage 2: the real Living Villages volume for the chosen candidate, emerged once.
    local function stage2(job, finish)
        local entry, cand, ground = job.entry, job.cand, job.ground
        local plan, schematics = plan_for(entry, cand, ground)
        local ok, volume, vwhy = pcall(ops.terrain.volume, plan, schematics, {})
        if not ok or not volume then return finish("skipped: volume " .. tostring(ok and vwhy or volume)) end
        local rect = {x1 = volume.minp.x, z1 = volume.minp.z, x2 = volume.maxp.x, z2 = volume.maxp.z}
        local cols, cwhy = ops.road_columns(rect, C.ROAD_COLUMN_LIMIT)
        if not cols then return finish("skipped: " .. (cwhy == "budget" and "road_budget" or "road_unreadable")) end
        for _, c in ipairs(cols) do
            if c.kind ~= "road" then return finish("skipped: non_plain_road") end
        end
        job.real_rect = rect
        job.runs = sites.protected_runs(cols, rect)
        emerge(volume.minp, volume.maxp, STAGE2_TIMEOUT, function(loaded)
            job.safe(function()
                if not loaded then return finish("skipped: emerge timeout") end
                write(job, 1, finish)
            end)
        end)
    end

    -- Stage 1: ground heights of each remaining candidate's footprint plus yard.
    local function stage1(job, list, i, finish)
        local cand = list[i]
        if not cand then return finish("skipped: no site") end
        local r = cand.rect
        local y = cand.road_y
        local minp = {x = r.x1 - C.YARD, y = y - SCAN_BELOW, z = r.z1 - C.YARD}
        local maxp = {x = r.x2 + C.YARD, y = y + SCAN_ABOVE, z = r.z2 + C.YARD}
        emerge(minp, maxp, STAGE1_TIMEOUT, function(loaded)
            job.safe(function()
                if not loaded then return finish("skipped: emerge timeout") end
                local ground, why = sites.check_site(cand, y, ground_column(y), protected_at)
                if not ground then
                    job.reasons[#job.reasons + 1] = tostring(why)
                    return stage1(job, list, i + 1, finish)
                end
                job.cand, job.ground = cand, ground
                stage2(job, finish)
            end)
        end)
    end

    local function run(job, finish)
        local record = ops.load_record(job.segment_id)
        if type(record) ~= "table" or type(record.centerline) ~= "table" then return finish("skipped: no segment record") end
        if record.bridge or record.dock or record.track then return finish("skipped: not a plain road leg") end
        local leg = record.centerline
        local hash = sites.hash(job.segment_id)
        local entry = pick(catalog, hash)
        if not entry then return finish("skipped: empty catalog") end
        job.entry = entry
        local mid = leg[math.ceil(#leg / 2)]
        if not mid then return finish("skipped: empty leg") end
        local allowed, reason = sites.gate(job.segment_id, {x = mid.x, y = mid.y, z = mid.z},
            function(pos, radius) return store:nearest_within(pos, radius) end, ops.settlements_nearby, C)
        if not allowed then return finish("skipped: " .. tostring(reason)) end
        local list, players = {}, connected_players()
        job.reasons = {}
        for _, cand in ipairs(sites.candidates(leg, entry, hash)) do
            local reject = sites.reject_reason(cand, ops.road_columns, players, C)
            if reject then job.reasons[#job.reasons + 1] = reject else list[#list + 1] = cand end
        end
        if #list == 0 then return finish("skipped: " .. (job.reasons[1] or "no candidates")) end
        stage1(job, list, 1, finish)
    end

    local pump
    local function done(job, outcome)
        if outcome == "placed" then
            log("action", "placed " .. job.entry.id .. " at " .. job.cand.rect.x1 .. "," .. job.ground .. "," .. job.cand.rect.z1
                .. " for " .. job.segment_id)
        else
            local detail = job.reasons and #job.reasons > 0 and (" (" .. table.concat(job.reasons, ",") .. ")") or ""
            log(outcome:find("^uncertain") and "warning" or "action", job.segment_id .. " " .. outcome .. detail)
        end
        running = false
        ops.after(1, pump)
    end

    pump = function()
        if running or #queue == 0 then return end
        running = true
        local job = table.remove(queue, 1)
        local finished = false
        local function finish(outcome) if not finished then finished = true; done(job, outcome) end end
        job.safe = function(fn)
            local ok, err = pcall(fn)
            if not ok then finish("skipped: error " .. tostring(err)) end
        end
        job.safe(function() run(job, finish) end)
    end

    -- The growth hook. Memory only: a restart forgets the queue, which is acceptable.
    function self.enqueue(road_id, segment_id)
        if #queue >= QUEUE_MAX then
            log("action", segment_id .. " skipped: queue full")
            return false
        end
        queue[#queue + 1] = {road_id = road_id, segment_id = segment_id}
        ops.after(1, pump)
        return true
    end
    function self.pending() return #queue + (running and 1 or 0) end
    self.QUEUE_MAX = QUEUE_MAX
    return self
end

return service
