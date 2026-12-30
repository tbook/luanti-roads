-- SPDX-License-Identifier: GPL-3.0-or-later
-- Road growth lifecycle: seed recording for outward roads, explicit adoption,
-- one bounded destination-aware continuation cycle (sequential destination
-- attempts, then reserved directional fallback), and conservative status,
-- cancel, retry, retire and inspect operations. This module owns the durable
-- ordering (intent, prepared segment, registry reservation, durability wait,
-- single build, publication). Surveying, planning, composition and building
-- are injected and stay in their own modules. It never replays a build, never
-- releases an uncertain reservation and never repairs player edits.
local growth = {}

-- Shared cycle budget partition (design: "One destination-aware cycle").
local MAX_CHUNKS = 96             -- distinct mapchunks in the whole cycle
local DEST_CHUNKS = 64            -- destination attempts stop here; 32 stay for fallback
local MAX_EXPANSIONS = 150000
local DEST_EXPANSIONS = 50000     -- per destination attempt
local RESERVED_EXPANSIONS = 74000 -- never spent by destination attempts
local DOCK_EXPANSIONS = 12000
local SHORT_EXPANSIONS = 12000    -- short land targets (#166), after the bridge and before the track
local TRACK_EXPANSIONS = 12000    -- one track search (#177), after the short targets and before the dock
-- Restart points of the dock phase (#181): lattice points (4 nodes each) back along the last segment and
-- the direction faced (0 ahead, -1 or 1 to the side), nearest first. In the simulator 16 and 24 nodes back
-- added no docks over 8 nodes back, so only that distance is tried.
local DOCK_RESTARTS = {{back = 2, side = 0}, {back = 2, side = -1}, {back = 2, side = 1}}
local DOCK_PER_CANDIDATE = 4000
local BRIDGE_EXPANSIONS = 8000    -- two candidates of 4000 each, taken from the land fallback
local BRIDGE_PER_CANDIDATE = 4000
local LAND_FALLBACK_EXPANSIONS = RESERVED_EXPANSIONS - DOCK_EXPANSIONS - BRIDGE_EXPANSIONS - SHORT_EXPANSIONS - TRACK_EXPANSIONS
local MAX_ATTEMPTS = 6            -- 2 destination + 2 long fallback + 2 short fallback
local GOAL_MARGIN = 4             -- a goal beyond the near offsets keeps this many surveyed nodes around it
local MAX_REJECTED = 8            -- rejected destinations kept in an attempt summary
local MAX_CENTERLINE = 1024
local MAX_COLUMNS = 50000
local MAX_SAMPLES = 16            -- mismatches reported by inspect
local MAX_CLAIMS_PER_CYCLE = 8
local MAX_APPROACHES = 4
local MAX_ATTACHMENT_NODES = 1024 -- exact attachment nodes saved for inspection
local WRITER_WAIT = 180
-- Temporary conditions (a possible town site, terrain that keeps changing) leave a
-- road open and quiet for a while instead of stopping it. Session memory only.
local WAIT_BACKOFF = {30, 60, 120, 240, 300} -- seconds between automatic attempts
local WAIT_LOG_INTERVAL = 600
local MAX_WAITS = 128
local MAX_HOLDS = 8
local MAX_REPLANS = 2             -- fresh cycles after terrain changed before a build
local OWNER = "country_roads:growth"
-- Errors that prove a builder made no writes. A generic build_failed from the
-- builder callback is deliberately absent: it can follow the first write.
local ZERO_WRITE = {stale_plan = true, towns_busy = true, towns_conflict = true, write_budget = true,
    seam_changed = true, village_conflict = true, stale_destination = true}
local BUDGET = {survey_budget = true, expansion_budget = true}
local RETRYABLE_LAND = {bounded_no_route=true, expansion_budget=true, survey_budget=true,
    invalid_endpoint=true, blocked_destination=true, segment_too_short=true, road_overlap=true,
    composition_failed=true, attachment_rejected=true, attachment_unsupported=true, unsupported_attachment=true,
    incompatible_heading=true, stale_destination=true}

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
local function error_result(code, reason, extra)
    local result = extra or {}
    result.code = code; result.reason = reason
    return result
end
local function integer(n) return type(n) == "number" and n == math.floor(n) and math.abs(n) <= 31000 end
local function point(p) return type(p) == "table" and integer(p.x) and integer(p.y) and integer(p.z) end
local function key2(p) return p.x .. ":" .. p.z end
local function cardinal(d)
    return type(d) == "table" and integer(d.x) and integer(d.z) and math.abs(d.x) + math.abs(d.z) == 1
end

local REQUIRED = {"policy", "store", "jobs", "now", "after", "raster", "seam", "access", "has_timer", "classify",
    "load_area", "world_config", "survey", "start_survey", "new_planner", "compose", "start_build",
    "save_interval", "find_operation"}

function growth.new(ops)
    for _, name in ipairs(REQUIRED) do
        if ops == nil or ops[name] == nil then
            return nil, error_result("invalid_config", "growth service dependency is missing: " .. name)
        end
    end
    local store, jobs, raster, seam, access = ops.store, ops.jobs, ops.raster, ops.seam, ops.access
    local policy = ops.policy
    local self = {active = nil}
    local waits, wait_count = {}, 0

    local function log(level, message)
        if ops.log then pcall(ops.log, level, "[roads] " .. message) end
    end
    local function disabled() return store:health() end

    ------------------------------------------------------------ geometry
    -- Rasterized footprint columns (the swept raster; construction support and
    -- clearance occupy the same columns) of a stored or composed centerline,
    -- plus any extra surfaces (connector transitions) that cannot be derived.
    local function columns_of(centerline, extra, direct)
        if type(centerline) ~= "table" or #centerline < (direct and 1 or 2) or #centerline > MAX_CENTERLINE then
            return nil, error_result("invalid_geometry", "centerline must have 2 to " .. MAX_CENTERLINE .. " points")
        end
        local map, list = {}, {}
        local function add(p)
            local id = key2(p)
            if map[id] ~= nil and map[id] ~= p.y then
                return error_result("invalid_geometry", "conflicting footprint heights", {position = {x = p.x, y = p.y, z = p.z}})
            end
            if map[id] == nil then
                if #list >= MAX_COLUMNS then
                    return error_result("storage_budget", "footprint exceeds " .. MAX_COLUMNS .. " columns",
                        {limit = MAX_COLUMNS, observed = #list + 1})
                end
                map[id] = p.y; list[#list + 1] = {x = p.x, y = p.y, z = p.z}
            end
        end
        for i = 1, #centerline - 1 do
            if not point(centerline[i]) or not point(centerline[i + 1]) then
                return nil, error_result("invalid_geometry", "centerline point is invalid")
            end
            local edge = raster.segment(centerline[i], centerline[i + 1])
            if not edge then return nil, error_result("invalid_geometry", "centerline edge cannot be rasterized") end
            for _, p in ipairs(edge.columns) do
                local bad = add(p); if bad then return nil, bad end
            end
        end
        for _, p in ipairs(extra or {}) do
            if not point(p) then return nil, error_result("invalid_geometry", "extra footprint column is invalid") end
            local bad = add(p); if bad then return nil, bad end
        end
        return list, map
    end

    local function footprint_summary(list)
        local bounds, cells, ordered = nil, {}, {}
        for _, p in ipairs(list) do
            bounds = bounds or {x1 = p.x, z1 = p.z, x2 = p.x, z2 = p.z}
            bounds.x1 = math.min(bounds.x1, p.x); bounds.x2 = math.max(bounds.x2, p.x)
            bounds.z1 = math.min(bounds.z1, p.z); bounds.z2 = math.max(bounds.z2, p.z)
            local cell = store.cell(p.x, p.z)
            if not cells[cell] then cells[cell] = true; ordered[#ordered + 1] = cell end
        end
        table.sort(ordered)
        if #ordered > store.LIMITS.cells then
            return nil, error_result("storage_budget", "footprint touches " .. #ordered .. " index cells (limit "
                .. store.LIMITS.cells .. ")", {limit = store.LIMITS.cells, observed = #ordered})
        end
        return {bounds = bounds, cells = ordered, count = #list}
    end

    ------------------------------------------------------------ obstacles
    -- Footprint columns of one stored entry, checked against its index cells, and the
    -- kind of the entry: "dock", "bridge", "track" or "road". Returns list, kind or nil, error.
    local function stored_columns(id)
        local entry = store:entry(id)
        local record, why = store:load_record(id)
        if not entry or not record then return nil, why or error_result("road_index_corrupt", "entry " .. id .. " vanished") end
        local list, merr = columns_of(record.centerline, record.footprint and record.footprint.extra,
            (record.dock and record.dock.version == 2) or (record.bridge and record.bridge.kind == "direct")
            or record.track ~= nil)
        if not list then return nil, merr end
        local summary, serr = footprint_summary(list)
        if not summary then return nil, serr end
        local same = #summary.cells == #entry.cells
        for i, c in ipairs(summary.cells) do same = same and entry.cells[i] == c end
        if not same then
            return nil, error_result("road_index_corrupt", "stored footprint of " .. id .. " disagrees with its index cells")
        end
        local kind = "road"
        if type(record.dock) == "table" then kind = "dock"
        elseif type(record.bridge) == "table" then kind = "bridge"
        elseif type(record.track) == "table" then kind = "track" end
        return list, kind
    end

    -- Footprint columns of the given stored entries clipped to rect, minus the
    -- authenticated start-patch columns. An entry whose reconstructed index
    -- cells disagree with the registry is corrupt: fail closed.
    local function obstacle_mask(ids, rect, allowed)
        local mask = {}
        for _, id in ipairs(ids) do
            local list, merr = stored_columns(id)
            if not list then return nil, merr end
            for _, p in ipairs(list) do
                if p.x >= rect.x1 and p.x <= rect.x2 and p.z >= rect.z1 and p.z <= rect.z2 and not allowed[key2(p)] then
                    mask[key2(p)] = id
                end
            end
        end
        return mask
    end

    local function mask_terrain(terrain, mask)
        local wrapped = {}
        for k, v in pairs(terrain) do wrapped[k] = v end
        wrapped.get_column = function(x, z)
            if mask[x .. ":" .. z] then return {status = "structure", reason = "existing road footprint"} end
            return terrain.get_column(x, z)
        end
        return wrapped
    end

    local function seam_columns(patch)
        local allowed = {}
        for _, p in ipairs(patch.surfaces) do allowed[key2(p)] = true end
        return allowed
    end

    ------------------------------------------------------------ seam checks
    local function list_bounds(list)
        local minp, maxp
        for _, p in ipairs(list) do
            minp = minp or {x = p.x, y = p.y, z = p.z}; maxp = maxp or {x = p.x, y = p.y, z = p.z}
            for _, axis in ipairs({"x", "y", "z"}) do
                minp[axis] = math.min(minp[axis], p[axis]); maxp[axis] = math.max(maxp[axis], p[axis])
            end
        end
        return minp, maxp
    end
    local function patch_bounds(patch) return list_bounds(patch.preserved) end
    -- Existing mapblocks only: load_area never generates terrain. Seam nodes may
    -- unload during a survey or search, so callers that read them through the
    -- planner or composer load them again immediately before that call.
    local function load_seam(patch)
        local minp, maxp = patch_bounds(patch)
        local loaded, result = pcall(ops.load_area, minp, maxp)
        if not loaded or result == false then
            return error_result("seam_unavailable", "seam mapblocks could not be loaded", {position = minp})
        end
        return nil
    end
    local function check_seam(patch, owner)
        local valid, why = seam.validate(raster, patch)
        if not valid then return nil, why end
        local unavailable = load_seam(patch)
        if unavailable then return nil, unavailable end
        return seam.check_patch(patch.preserved, access, owner, ops.has_timer)
    end

    ------------------------------------------------------------ outward seeds
    -- Raster columns of a track's far road (the edges after its path), or nil.
    local function track_far_columns(far)
        if type(far) ~= "table" or type(far.centerline) ~= "table" or type(far.headings) ~= "table"
            or #far.centerline ~= #far.headings + 1 or #far.headings > 8 then return nil end
        local columns, seen = {}, {}
        for i = 1, #far.headings do
            if not point(far.centerline[i]) or not point(far.centerline[i + 1]) then return nil end
            local edge = raster.segment(far.centerline[i], far.centerline[i + 1])
            if not edge then return nil end
            for _, p in ipairs(edge.columns) do
                if seen[key2(p)] ~= nil and seen[key2(p)] ~= p.y then return nil end
                if seen[key2(p)] == nil then seen[key2(p)] = p.y; columns[#columns + 1] = p end
            end
        end
        return columns
    end

    -- Source surfaces exactly as seam.derive expects them: the swept raster of
    -- the whole plan plus connector transition surfaces.
    local function source_surfaces(plan)
        local list, map = columns_of(plan.centerline, nil, (plan.version == 4 and plan.dock and plan.dock.geometry.version == 2)
            or (plan.version == 5 and type(plan.bridge) == "table" and type(plan.bridge.geometry) == "table"
                and plan.bridge.geometry.kind == "direct") or plan.version == 6)
        if not list then return nil, map end
        local extra = {}
        for _, endpoint in pairs(plan.endpoints or {}) do
            local transition = type(endpoint) == "table" and endpoint.connector and endpoint.connector.transition
            for _, p in ipairs(transition and transition.surfaces or {}) do
                if not point(p) then return nil, error_result("invalid_geometry", "transition surface is invalid") end
                if map[key2(p)] == nil then
                    map[key2(p)] = p.y; list[#list + 1] = {x = p.x, y = p.y, z = p.z}
                    extra[#extra + 1] = {x = p.x, y = p.y, z = p.z}
                    if #list > MAX_COLUMNS then
                        return nil, error_result("storage_budget", "footprint exceeds " .. MAX_COLUMNS .. " columns")
                    end
                end
            end
        end
        if plan.version == 4 then
            local d = type(plan.dock) == "table" and plan.dock.geometry
            if type(d) ~= "table" or (d.version ~= 1 and d.version ~= 2) or d.material ~= "mcl_core:wood" or d.width ~= 3
                or not point(d.landing) or not cardinal(d.direction) or not integer(d.water_y)
                or d.deck_y ~= d.water_y + 1 or (d.version == 1 and d.landing.y ~= d.deck_y)
                or (d.version == 2 and (d.deck_start_row ~= 2 or d.deck_y < d.landing.y or d.deck_y > d.landing.y + 1))
                or not integer(d.first_water_row) or d.first_water_row < (d.version == 2 and 2 or 1) or d.first_water_row > 4
                or d.length ~= d.first_water_row + 10 then
                return nil, error_result("invalid_geometry", "invalid terminal dock geometry")
            end
            local dx, dz = d.direction.x, d.direction.z
            local heading = dx == 1 and 0 or dz == 1 and 2 or dx == -1 and 4 or 6
            if d.arrival_heading ~= heading then
                return nil, error_result("invalid_geometry", "invalid terminal dock heading")
            end
            for row = d.version == 2 and 2 or 0, d.length - 1 do
                for side = -1, 1 do
                    local p = {x = d.landing.x + row * dx - side * dz, y = d.deck_y,
                        z = d.landing.z + row * dz + side * dx}
                    if not point(p) then return nil, error_result("invalid_geometry", "dock exceeds coordinate limits") end
                    local key = key2(p)
                    if map[key] ~= nil and map[key] ~= p.y then
                        return nil, error_result("invalid_geometry", "dock conflicts with approach height", {position = p})
                    end
                    if map[key] == nil then
                        map[key] = p.y; list[#list + 1] = p; extra[#extra + 1] = p
                        if #list > MAX_COLUMNS then return nil, error_result("storage_budget", "dock footprint exceeds limit") end
                    end
                end
            end
        end
        -- A bridge or track keeps its own surfaces apart from the centerline: they are footprint extras.
        local added
        if plan.version == 5 then
            -- The deck and the far edge.
            local b = type(plan.bridge) == "table" and plan.bridge or {}
            local g, far = b.geometry, b.far
            local fp = ops.bridge_geometry and type(g) == "table" and ops.bridge_geometry.footprints(g)
            if not fp or type(far) ~= "table" or type(far.centerline) ~= "table" or #far.centerline ~= 2
                or not point(far.centerline[1]) or not point(far.centerline[2]) then
                return nil, error_result("invalid_geometry", "invalid bridge geometry")
            end
            local edge = raster.segment(far.centerline[1], far.centerline[2])
            if not edge then return nil, error_result("invalid_geometry", "bridge far edge cannot be rasterized") end
            added = {}
            for _, p in ipairs(fp.deck) do added[#added + 1] = p end
            for _, p in ipairs(edge.columns) do added[#added + 1] = p end
        elseif plan.version == 6 then
            -- The far road, then the track path.
            local t = type(plan.track) == "table" and plan.track or {}
            local far_columns = track_far_columns(t.far)
            if not far_columns or type(t.path) ~= "table" then return nil, error_result("invalid_geometry", "invalid track geometry") end
            added = far_columns
            for _, p in ipairs(t.path) do added[#added + 1] = p end
        end
        for _, p in ipairs(added or {}) do
            if not point(p) then return nil, error_result("invalid_geometry", "bridge or track column is invalid") end
            local key = key2(p)
            if map[key] ~= nil and map[key] ~= p.y then
                return nil, error_result("invalid_geometry", "bridge or track conflicts with approach height", {position = p})
            end
            if map[key] == nil then
                map[key] = p.y; list[#list + 1] = {x = p.x, y = p.y, z = p.z}; extra[#extra + 1] = {x = p.x, y = p.y, z = p.z}
                if #list > MAX_COLUMNS then return nil, error_result("storage_budget", "bridge or track footprint exceeds limit") end
            end
        end
        return list, extra
    end

    -- Existing mapblocks only: each distinct 16-node block of the expectations,
    -- loaded as the builder loads them. Called in the same callback as the reads.
    local function load_expectation_blocks(plan)
        local seen = {}
        for _, p in ipairs(plan.expectations) do
            local x, y, z = math.floor(p.x / 16) * 16, math.floor(p.y / 16) * 16, math.floor(p.z / 16) * 16
            local key = x .. ":" .. y .. ":" .. z
            if not seen[key] then
                seen[key] = true
                local loaded, result = pcall(ops.load_area, {x = x, y = y, z = z}, {x = x + 15, y = y + 15, z = z + 15})
                if not loaded or result == false then
                    return error_result("seed_unavailable", "expected mapblocks could not be loaded", {position = {x = p.x, y = p.y, z = p.z}})
                end
            end
        end
        return nil
    end

    local function capture_snapshot(plan)
        local unavailable = load_expectation_blocks(plan)
        if unavailable then return nil, unavailable end
        local snapshot = {}
        for _, p in ipairs(plan.expectations) do
            local ok, node = pcall(access.get_node, p)
            if not ok or type(node) ~= "table" or type(node.name) ~= "string" then
                return nil, error_result("seed_unavailable", "an expected node could not be read", {position = {x = p.x, y = p.y, z = p.z}})
            end
            local m_ok, meta = pcall(access.has_metadata, p)
            local p_ok, protected = pcall(access.is_protected, p, plan.owner)
            local t_ok, timer = pcall(ops.has_timer, p)
            if not (m_ok and p_ok and t_ok) then
                return nil, error_result("seed_unavailable", "node state could not be read", {position = {x = p.x, y = p.y, z = p.z}})
            end
            snapshot[#snapshot + 1] = {x = p.x, y = p.y, z = p.z, name = node.name, param2 = node.param2,
                has_metadata = meta, protected = protected, has_timer = timer}
        end
        return snapshot
    end

    -- Save a bounded post-build check: all writes and every deck surface,
    -- including any no-op deck writes. The builder separately preflights the
    -- full plan's observations, including the broad-water evidence.
    local function terminal_verification(plan, snapshot)
        local expected, final = {}, {}
        local function key(p) return p.x .. ":" .. p.y .. ":" .. p.z end
        for _, p in ipairs(snapshot) do expected[key(p)] = p end
        local function add(p, name, param2)
            local id = key(p)
            if not expected[id] or type(name) ~= "string" or name == "" then return false end
            final[id] = {x = p.x, y = p.y, z = p.z, name = name, param2 = param2 or 0,
                has_metadata = false, protected = false}
            return true
        end
        local d = plan.dock.geometry
        local deck = {}
        for row = d.version == 2 and 2 or 0, d.length - 1 do for side = -1, 1 do
            local p = {x = d.landing.x + row * d.direction.x - side * d.direction.z, y = d.deck_y,
                z = d.landing.z + row * d.direction.z + side * d.direction.x}
            deck[key(p)] = true
            if not add(p, d.material, 0) then return nil, error_result("invalid_geometry", "missing dock surface observation", {position = p}) end
        end end
        local seen = {}
        for _, w in ipairs(plan.writes) do
            local id = key(w)
            if seen[id] then return nil, error_result("invalid_geometry", "duplicate terminal write", {position = w}) end
            seen[id] = true
            local name = w.kind == "road" and (w.name or "mcl_core:cobble")
                or w.kind == "air" and "air" or (w.kind == "fill" or w.kind == "dock") and w.material
            if deck[id] and (w.kind ~= "dock" or name ~= d.material or (w.param2 or 0) ~= 0) then
                return nil, error_result("invalid_geometry", "dock surface write conflicts with geometry", {position = w})
            end
            if not add(w, name, w.param2) then return nil, error_result("invalid_geometry", "invalid or unobserved terminal write", {position = w}) end
        end
        local result = {}
        for _, p in pairs(final) do result[#result + 1] = p end
        table.sort(result, function(a, b)
            if a.x ~= b.x then return a.x < b.x end
            if a.y ~= b.y then return a.y < b.y end
            return a.z < b.z
        end)
        return result
    end

    -- Bounded post-build check of a bridge: every deck plank and its three
    -- headroom nodes (at most 48 + 144), each observed before the writes. The
    -- far edge and the next seam are verified separately through the seam.
    local function bridge_verification(plan, snapshot)
        local g = plan.bridge.geometry
        local fp = ops.bridge_geometry.footprints(g)
        if not fp then return nil, error_result("invalid_geometry", "invalid bridge geometry") end
        local observed = {}
        local function key(p) return p.x .. ":" .. p.y .. ":" .. p.z end
        for _, p in ipairs(snapshot) do observed[key(p)] = p end
        local deck, nodes = {}, {}
        local function add(p, name)
            if not observed[key(p)] then return false end
            nodes[#nodes + 1] = {x = p.x, y = p.y, z = p.z, name = name, param2 = 0, has_metadata = false, protected = false}
            return true
        end
        for _, p in ipairs(fp.deck) do
            deck[key(p)] = true
            if not add(p, g.material) then
                return nil, error_result("invalid_geometry", "missing bridge deck observation", {position = p})
            end
            for dy = 1, 3 do
                local q = {x = p.x, y = p.y + dy, z = p.z}
                if not add(q, "air") then
                    return nil, error_result("invalid_geometry", "missing bridge headroom observation", {position = q})
                end
            end
        end
        -- The bottom half of a two-node plant under a deck plank is cleared. It is
        -- checked here but not saved: nearby water may later flow into the cleared
        -- node, and that must not make inspect report a mismatch.
        local clears, cwhy = ops.bridge_geometry.paired_clears(fp.deck, function(x, y, z) return observed[x .. ":" .. y .. ":" .. z] end, ops.classify)
        if not clears then return nil, error_result("invalid_geometry", cwhy) end
        local written = {}
        for _, w in ipairs(plan.writes) do
            if w.kind == "deck" then
                if not deck[key(w)] or w.material ~= g.material then
                    return nil, error_result("invalid_geometry", "bridge write is not on the deck", {position = w})
                end
                written[key(w)] = true
            end
        end
        for id in pairs(deck) do
            if not written[id] then return nil, error_result("invalid_geometry", "bridge deck write is missing") end
        end
        table.sort(nodes, function(a, b)
            if a.x ~= b.x then return a.x < b.x end
            if a.y ~= b.y then return a.y < b.y end
            return a.z < b.z
        end)
        return nodes
    end

    -- Bounded post-build check of a footbridge: each plank and its three clear nodes above, observed
    -- before the writes. The track's far road is verified through the next seam.
    local function track_verification(plan, snapshot)
        local observed = {}
        for _, p in ipairs(snapshot) do observed[p.x .. ":" .. p.y .. ":" .. p.z] = true end
        local nodes = {}
        for _, c in ipairs(plan.track.path) do
            if c.deck then
                for dy = 0, 3 do
                    if not observed[c.x .. ":" .. (c.y + dy) .. ":" .. c.z] then
                        return nil, error_result("invalid_geometry", "missing footbridge observation", {position = c})
                    end
                    nodes[#nodes + 1] = {x = c.x, y = c.y + dy, z = c.z, name = dy == 0 and ops.track.DECK_MATERIAL or "air",
                        param2 = 0, has_metadata = false, protected = false}
                end
            end
        end
        return nodes
    end

    local function verify_terminal(nodes, owner)
        local unavailable = load_expectation_blocks({expectations = nodes})
        if unavailable then return nil, unavailable end
        for _, p in ipairs(nodes) do
            local ok, node = pcall(access.get_node, p)
            local mok, meta = pcall(access.has_metadata, p)
            local pok, protected = pcall(access.is_protected, p, owner)
            local tok, timer = pcall(ops.has_timer, p)
            if not ok or not seam.matches_node(p, node) or not mok or meta ~= false
                or not pok or protected ~= false or not tok or timer ~= false then
                return nil, error_result("terminal_unverified", "terminal node differs from its intended state", {position = p})
            end
        end
        return true
    end

    -- The exact intended final nodes of a final attachment, saved with the
    -- segment so that inspection after an interruption can compare them: the
    -- preserved exit nodes (as read before the writes) and the transition's
    -- road blocks with their clearance. Bounded; an attachment that does not fit
    -- is rejected before any write.
    local function attachment_nodes(plan)
        local connector = plan.endpoints and plan.endpoints.goal and plan.endpoints.goal.connector
        if type(connector) ~= "table" then return nil end
        local nodes = {}
        local function add(p, name, param2)
            nodes[#nodes + 1] = {x = p.x, y = p.y, z = p.z, name = name, param2 = param2}
        end
        for _, p in ipairs(connector.preserved or {}) do add(p, p.name, p.param2) end
        for _, p in ipairs(connector.transition and connector.transition.surfaces or {}) do
            add(p, "mcl_core:cobble", 0)
            for dy = 1, 3 do add({x = p.x, y = p.y + dy, z = p.z}, "air", 0) end
        end
        if #nodes > MAX_ATTACHMENT_NODES then
            return nil, error_result("storage_budget", "the attachment has " .. #nodes .. " exact nodes (limit "
                .. MAX_ATTACHMENT_NODES .. ")", {limit = MAX_ATTACHMENT_NODES, observed = #nodes})
        end
        return {kind = "published_exit", landing = copy(connector.landing), exit = copy(connector.exit), nodes = nodes}
    end

    local hooks = {}
    local function seed_id(op_id) return "growth:v1:" .. op_id .. ":s1" end

    -- Persist the intended seed before the outward builder is started. On any
    -- failure the outward road simply is not growth-ready; its own reservation
    -- rules are unaffected.
    function hooks.prepare(op, plan, descriptor)
        local ok, why = disabled(); if not ok then return nil, why end
        if type(plan) ~= "table" or type(plan.owner) ~= "string" or type(plan.centerline) ~= "table" then
            return nil, error_result("seed_unavailable", "the outward plan has no growth geometry")
        end
        local list, extra = source_surfaces(plan)
        if not list then return nil, extra end
        local snapshot, serr = capture_snapshot(plan)
        if not snapshot then return nil, serr end
        local derived, derr = seam.derive(raster, plan, list, snapshot, ops.classify)
        if not derived then return nil, derr end
        local summary, ferr = footprint_summary(list)
        if not summary then return nil, ferr end
        summary.extra = extra
        local id = seed_id(op.op_id)
        local road_id = "growth:v1:" .. op.op_id
        -- Growth keeps the operation's assigned direction when it has one.
        local assigned = type(op.policy) == "table" and op.policy.assigned or nil
        local outward_direction = cardinal(assigned) and assigned or descriptor.direction
        local record = {schema = 1, kind = "seed", id = id, road_id = road_id, origin_op_id = op.op_id,
            settlement_id = op.settlement_id, exit_id = op.exit_id, sequence = 1, from_revision = 0,
            owner = plan.owner, geometry_version = 1, policy_version = 1,
            centerline = copy(plan.centerline), headings = copy(plan.headings),
            terminal = copy(derived.endpoint), terminal_heading = derived.heading,
            preferred = {x = outward_direction.x, z = outward_direction.z},
            footprint = summary, next_seam = derived, state = "intended", created_at = store:now()}
        local bytes, save_err = store:save_record(record)
        if not bytes then return nil, save_err end
        local updated, update_err = store:update(function(d)
            if d.segs[id] then return nil, error_result("duplicate_seed", "seed " .. id .. " already exists") end
            d.segs[id] = {kind = "seed", state = "intended", writes = "unknown", cells = copy(summary.cells),
                bounds = copy(summary.bounds), bytes = bytes, origin_op_id = op.op_id,
                settlement_id = op.settlement_id, exit_id = op.exit_id}
            return true
        end)
        if not updated then store:remove_record(id); return nil, update_err end
        return {seed_id = id, state = "intended"}
    end

    -- After a built/all outcome: compare the exact patch with the world and
    -- only then mark the seed verified. Any failure leaves it "intended"
    -- (reserved, not growth-ready).
    function hooks.verify(seed)
        local ok, why = disabled(); if not ok then return nil, why end
        local entry = store:entry(seed.seed_id)
        local record, rerr = store:load_record(seed.seed_id)
        if not entry or not record or record.state ~= "intended" then return nil, rerr or error_result("seed_unavailable", "seed is not pending verification") end
        local good, cerr = check_seam(record.next_seam, record.owner)
        if not good then return nil, cerr end
        record.state = "verified"
        local bytes, save_err = store:save_record(record)
        if not bytes then return nil, save_err end
        local updated, update_err = store:update(function(d)
            local e = d.segs[seed.seed_id]
            if not e or e.state ~= "intended" then return nil, error_result("seed_unavailable", "seed changed during verification") end
            e.state = "verified"; e.writes = "all"; e.bytes = bytes
            return true
        end)
        if not updated then return nil, update_err end
        return {seed_id = seed.seed_id, state = "verified"}
    end

    -- The outward operation provably wrote nothing: release the seed.
    function hooks.void(seed)
        local entry = store:entry(seed.seed_id)
        if not entry or entry.kind ~= "seed" or entry.road_id then return true end
        local settled = store:settle(function(d)
            local e = d.segs[seed.seed_id]
            if e and e.kind == "seed" and not e.road_id then d.segs[seed.seed_id] = nil end
        end)
        if settled == true then store:remove_record(seed.seed_id) end
        return settled
    end

    -- Incoming claim on a full exit id. Returns claim | nil, and an error when
    -- claims cannot be established (the caller must fail closed).
    function hooks.claim(settlement_id, exit_id)
        local ok, why = disabled(); if not ok then return nil, why end
        local claim = store:claim("exit:" .. settlement_id .. "/" .. exit_id)
        if claim then return {kind = claim.kind, road_id = claim.road_id, segment_id = claim.segment_id, state = claim.state} end
        return nil
    end
    self.hooks = hooks

    -- Startup sweep: reconcile seeds whose outward operation provably wrote
    -- nothing. Everything else stays reserved. Never builds or repairs.
    function self:recover()
        local ok, why = disabled()
        if not ok then log("error", "growth recovery: " .. tostring(why.reason)); return nil, why end
        local summary = {roads = #store:road_ids(), seeds = 0, voided = 0, kept = 0}
        for _, id in ipairs(store:entry_ids()) do
            local e = store:entry(id)
            if e.kind == "seed" and not e.road_id and e.state == "intended" then
                summary.seeds = summary.seeds + 1
                local op = ops.find_operation(e.origin_op_id)
                if op and op.writes == "none" and (op.state == "failed" or op.state == "cancelled" or op.state == "interrupted") then
                    hooks.void({seed_id = id}); summary.voided = summary.voided + 1
                else
                    summary.kept = summary.kept + 1
                end
            end
        end
        return summary
    end

    ------------------------------------------------------------ adoption
    function self:adopt(op_id, actor)
        local ok, why = disabled(); if not ok then return nil, why end
        if type(op_id) ~= "string" or op_id == "" then
            return nil, error_result("invalid_request", "an outward operation id is required")
        end
        local road_id = "growth:v1:" .. op_id
        if store:road(road_id) then return road_id end -- idempotent
        local op = ops.find_operation(op_id)
        if not op then return nil, error_result("unknown_operation", "no outward operation " .. op_id) end
        local function refuse(code, reason) return nil, error_result(code, reason, {op_id = op_id}) end
        if op.kind == "local_path" then return refuse("not_adoptable", "a local path never grows") end
        if op.state ~= "built" or op.writes ~= "all" then
            return refuse("not_adoptable", "only a built outward road (state " .. tostring(op.state) .. ", writes "
                .. tostring(op.writes) .. ") can be adopted")
        end
        if op.persist_failed then return refuse("not_adoptable", "the outward record is not durably saved") end
        if type(op.growth) ~= "table" or type(op.growth.seed_id) ~= "string" then
            return refuse("legacy_unadoptable", "this outward road was recorded without an intended growth seed; "
                .. "it can never be adopted, even if it still looks correct")
        end
        if op.growth.state ~= "verified" then
            return refuse("seed_unverified", "the growth seed was not verified after construction (" .. tostring(op.growth.state) .. ")")
        end
        local entry = store:entry(op.growth.seed_id)
        local record, rerr = store:load_record(op.growth.seed_id)
        if not entry or entry.kind ~= "seed" or entry.state ~= "verified" or entry.origin_op_id ~= op_id or not record then
            return refuse("seed_unverified", "the durable seed is missing, malformed or not verified" .. (rerr and (": " .. rerr.reason) or ""))
        end
        local road = op.road
        if record.state ~= "verified" or record.origin_op_id ~= op_id or record.settlement_id ~= op.settlement_id
            or record.exit_id ~= op.exit_id or type(road) ~= "table" or not point(road.terminal)
            or road.terminal.x ~= record.terminal.x or road.terminal.y ~= record.terminal.y or road.terminal.z ~= record.terminal.z
            or road.terminal_heading ~= record.terminal_heading or #road.centerline ~= #record.centerline
            or not cardinal(record.preferred) then
            return refuse("seed_mismatch", "the seed does not match the outward operation")
        end
        for i, p in ipairs(road.centerline) do
            local q = record.centerline[i]
            if not q or p.x ~= q.x or p.y ~= q.y or p.z ~= q.z then
                return refuse("seed_mismatch", "the seed geometry differs from the outward road")
            end
        end
        local good, serr = check_seam(record.next_seam, record.owner)
        if not good then return nil, serr end
        local updated, uerr = store:update(function(d)
            local e = d.segs[op.growth.seed_id]
            if not e or e.state ~= "verified" or e.road_id then return nil, error_result("seed_unverified", "seed changed during adoption") end
            if d.roads[road_id] then return true end
            e.road_id = road_id
            d.roads[road_id] = {origin_op_id = op_id, source = {settlement_id = op.settlement_id, exit_id = op.exit_id},
                preferred = copy(record.preferred), revision = 1, endpoint = copy(record.terminal),
                local_heading = record.terminal_heading, last_segment_id = op.growth.seed_id,
                segments = {op.growth.seed_id}, state = "open", next_seq = 2, activation = "needs_departure",
                attempts = {}, adopted_by = actor, adopted_at = store:now()}
            return true
        end)
        if not updated then return nil, uerr end
        return road_id
    end

    ------------------------------------------------------------ summaries
    -- Small durable summary of the short land phase (#166); the lengths tried are
    -- listed with the attempt's targets.
    local function short_summary(short)
        return {ran = short.ran or false, used_expansions = short.used_expansions,
            remaining_expansions = short.remaining_expansions, reason = short.reason}
    end
    local function trimmed(road)
        local attempts = {}
        for i = math.max(1, #(road.attempts or {}) - store.LIMITS.attempts + 1), #(road.attempts or {}) do
            attempts[#attempts + 1] = copy(road.attempts[i])
        end
        return attempts
    end
    local CONSERVATIVE = {
        uncertain = "Writes may have happened. The reservation is kept; this version never promotes, repairs or replays "
            .. "uncertain work. Use inspect to compare the world; further growth needs a separately reviewed recovery decision.",
        retired = "Growth is stopped; every reservation is retained.",
    }
    local function summarize(road_id, road)
        local act = self.active and self.active.road_id == road_id and self.active or nil
        local latest = road.attempts and road.attempts[#road.attempts] or nil
        local view = act and {scan = act.scan, candidates = act.candidates, rejected = act.rejected, dock = act.dock,
            bridge = act.bridge, short = act.short and short_summary(act.short) or nil, track = act.track} or latest or {}
        local timings
        if act then
            timings = copy(act.timings)
            timings[act.stage] = (timings[act.stage] or 0) + math.max(0, ops.now() - act.stage_at)
        end
        local w = waits[road_id]
        local waiting
        if w and w.revision == road.revision and road.state == "open" and w.retry_at then
            waiting = {kind = w.kind, ids = copy(w.ids), reason = w.reason, attempts = w.count,
                retry_in = math.max(0, math.ceil(w.retry_at - ops.now() - 1e-6))}
        end
        return {road_id = road_id, origin_op_id = road.origin_op_id, source = copy(road.source), state = road.state, waiting = waiting,
            revision = road.revision, endpoint = copy(road.endpoint), local_heading = road.local_heading,
            preferred = copy(road.preferred), last_segment_id = road.last_segment_id, activation = road.activation,
            segments = #road.segments, pending = copy(road.pending), stop = copy(road.stop),
            retired = copy(road.retired), attempts = trimmed(road), next_seq = road.next_seq,
            stage = act and act.stage or nil, timings = timings, active = act ~= nil, explanation = CONSERVATIVE[road.state],
            scan = copy(view.scan), candidates = copy(view.candidates), rejected = copy(view.rejected), dock = copy(view.dock),
            bridge = copy(view.bridge), short = copy(view.short), track = copy(view.track),
            result = latest and latest.result or nil, connected = copy(road.connected), completion = copy(road.completion),
            budgets = {chunks = MAX_CHUNKS, expansions = MAX_EXPANSIONS, destination_chunks = DEST_CHUNKS,
                reserved_chunks = MAX_CHUNKS - DEST_CHUNKS, destination_expansions = DEST_EXPANSIONS,
                reserved_expansions = RESERVED_EXPANSIONS, attempts = MAX_ATTEMPTS,
                dock_expansions = DOCK_EXPANSIONS, dock_per_candidate = DOCK_PER_CANDIDATE,
                bridge_expansions = BRIDGE_EXPANSIONS, bridge_per_candidate = BRIDGE_PER_CANDIDATE,
                short_expansions = SHORT_EXPANSIONS, track_expansions = TRACK_EXPANSIONS,
                used_chunks = act and act.agg.chunks or nil, used_expansions = act and act.agg.expansions or nil}}
    end
    -- The latest segment's bridge, when it is one. Reads one segment record, so it
    -- is used by status and inspect only, never by notify.
    local function last_bridge(road)
        if not road.last_segment_id then return nil end
        local record = store:load_record(road.last_segment_id)
        local b = record and type(record.bridge) == "table" and record.bridge or nil
        if not b then return nil end
        local far = type(b.far) == "table" and type(b.far.centerline) == "table" and b.far.centerline or nil
        return {kind = b.kind, span = b.length, deck_y = b.deck_y, landing = copy(b.landing),
            far_bank = far and copy(far[#far]) or nil}
    end
    local function notify(road_id)
        if ops.notify then
            local road = store:road(road_id)
            if road then pcall(ops.notify, road_id, summarize(road_id, road)) end
        end
    end

    function self:status(road_id)
        local ok, why = disabled(); if not ok then return nil, why end
        if road_id == nil then
            local ids = store:road_ids()
            local list = {}
            for i = 1, math.min(#ids, store.LIMITS.roads) do
                local road = store:road(ids[i])
                list[#list + 1] = {road_id = ids[i], state = road.state, revision = road.revision}
            end
            return {health = "ok", counts = store:counts(), roads = list}
        end
        local road = store:road(road_id)
        if not road then return nil, error_result("unknown_road", "no growth road " .. tostring(road_id)) end
        local report = summarize(road_id, road)
        report.last_bridge = last_bridge(road)
        return report
    end

    ------------------------------------------------------------ cycle
    local function current(act, token) return self.active == act and act.token == token end

    local function cancel_work(act)
        if act.survey then pcall(act.survey.cancel, act.survey) end
        if act.search then pcall(act.search.cancel, act.search) end
        if act.dock_job then pcall(act.dock_job.cancel, act.dock_job) end
        if act.bridge_job then pcall(act.bridge_job.cancel, act.bridge_job) end
        if act.builder then pcall(act.builder.cancel, act.builder) end
        act.survey, act.search, act.builder, act.terrain, act.plan = nil, nil, nil, nil, nil
    end

    -- Invalidate callbacks, stop outstanding work and free the slot.
    local function end_cycle(act)
        if self.active ~= act then return false end
        cancel_work(act)
        act.token = act.token + 1
        self.active = nil
        jobs:release(act.slot)
        return true
    end

    local function push_attempt(road, act, outcome, err, result)
        road.attempts = road.attempts or {}
        road.attempts[#road.attempts + 1] = {segment_id = act.segment_id, sequence = act.sequence,
            from_revision = act.from_revision, outcome = outcome, code = err and err.code, reason = err and err.reason,
            result = result, scan = copy(act.scan), candidates = copy(act.candidates), rejected = copy(act.rejected),
            targets = copy(act.log), chunks = act.agg.chunks, expansions = act.agg.expansions,
            dock = copy(act.dock or {ran = false, remaining_expansions = DOCK_EXPANSIONS}),
            bridge = copy(act.bridge or {ran = false, remaining_expansions = BRIDGE_EXPANSIONS}),
            short = act.short and short_summary(act.short) or {ran = false, remaining_expansions = SHORT_EXPANSIONS},
            track = act.track and copy(act.track) or {ran = false, remaining_expansions = TRACK_EXPANSIONS}}
        while #road.attempts > store.LIMITS.attempts do table.remove(road.attempts, 1) end
    end

    local function stop_fields(err)
        return {code = err.code, reason = err.reason, position = copy(err.position), limit = err.limit, observed = err.observed,
            attempted = copy(err.attempted)}
    end

    -- Village spawn (#228): a road that has just ended for good, live only. The hook can never
    -- change the road outcome, so an error is logged and dropped.
    local function road_ended(road_id, info)
        if not info or not ops.on_road_ended then return end
        local called, why = pcall(ops.on_road_ended, road_id, info)
        if not called then log("warning", "road end hook failed: " .. tostring(why)) end
    end

    -- Known zero writes: release this segment's intent, reservation and claims.
    local function release_zero(act, err, outcome, reopen)
        local sid = act.segment_id
        local ended
        local persisted = store:settle(function(d)
            local road = d.roads[act.road_id]
            if not road or not road.pending or road.pending.segment_id ~= sid then return end
            d.segs[sid] = nil
            for i, id in ipairs(road.segments) do if id == sid then table.remove(road.segments, i); break end end
            for cid, claim in pairs(d.claims) do if claim.segment_id == sid then d.claims[cid] = nil end end
            road.pending = nil
            if reopen then
                -- Nothing was written and the same endpoint may grow again.
                road.state = "open"; road.stop = nil; road.activation = "needs_departure"
                local last = road.attempts and road.attempts[#road.attempts]
                if last and last.outcome == outcome then table.remove(road.attempts) end
            else
                road.state = "stopped"; road.stop = stop_fields(err)
                ended = {revision = road.revision, endpoint = copy(road.endpoint), local_heading = road.local_heading, kind = "stopped"}
            end
            push_attempt(road, act, outcome or "blocked", err)
        end)
        if persisted == true then
            store:remove_record(sid)
            road_ended(act.road_id, ended)
        elseif persisted == false then
            -- The stored registry may still reserve this segment (restart makes it
            -- uncertain), so its geometry record must stay readable.
            log("warning", "growth stop of " .. act.road_id .. " could not be saved; the stored registry may still "
                .. "reserve the segment and restart will report it uncertain")
        end
    end

    -- Possible writes: keep every reservation, mark uncertain.
    local function mark_uncertain(act, err, writes)
        local sid = act.segment_id
        store:settle(function(d)
            local road = d.roads[act.road_id]
            if not road or not road.pending or road.pending.segment_id ~= sid then return end
            road.state = "uncertain"; road.pending.state = "uncertain"; road.pending.writes = writes or "unknown"
            road.stop = stop_fields(err)
            local e = d.segs[sid]
            if e then e.state = "uncertain"; e.writes = writes or "unknown" end
            for _, claim in pairs(d.claims) do if claim.segment_id == sid then claim.state = "uncertain" end end
            push_attempt(road, act, "uncertain", err)
        end)
    end

    local function attach_attempted(act, err)
        if err.attempted == nil and #act.log > 0 then
            err.attempted = {}
            for _, e in ipairs(act.log) do
                err.attempted[#err.attempted + 1] = {kind = e.kind, length = e.length, approach_id = e.approach_id,
                    mode = e.mode, outcome = e.outcome}
            end
        end
    end
    local function finish_zero(act, err, outcome)
        if self.active ~= act then return end
        attach_attempted(act, err)
        end_cycle(act)
        release_zero(act, err, outcome)
        if waits[act.road_id] then waits[act.road_id] = nil; wait_count = wait_count - 1 end
        notify(act.road_id)
    end

    ------------------------------------------------------------ waiting
    local function wait_entry(road_id, revision)
        local w = waits[road_id]
        if w and w.revision == revision then return w end
        if not w then
            if wait_count >= MAX_WAITS then waits, wait_count = {}, 0 end
            wait_count = wait_count + 1
        end
        w = {revision = revision, replans = 0, count = 0}
        waits[road_id] = w
        return w
    end

    -- Candidate site ids that masked this cycle's survey areas, recorded from the
    -- exclusion snapshot taken when each area was masked.
    local function note_holds(act, holds)
        act.holds = act.holds or {}
        for _, id in ipairs(type(holds) == "table" and holds or {}) do
            local known = false
            for _, h in ipairs(act.holds) do known = known or h == id end
            if not known and #act.holds < MAX_HOLDS then act.holds[#act.holds + 1] = tostring(id) end
        end
    end

    -- Known zero writes, but the failure is temporary: leave the road open at the
    -- same revision and space out the next automatic attempt.
    local function finish_waiting(act, err, kind, ids)
        if self.active ~= act then return end
        attach_attempted(act, err)
        end_cycle(act)
        local w = wait_entry(act.road_id, act.from_revision)
        local now = ops.now()
        w.kind, w.ids, w.reason, w.count = kind, copy(ids or {}), err.reason, w.count + 1
        w.retry_at = now + WAIT_BACKOFF[math.min(w.count, #WAIT_BACKOFF)]
        local signature = kind .. ":" .. table.concat(w.ids, ",")
        if w.logged ~= signature or now - (w.logged_at or 0) >= WAIT_LOG_INTERVAL then
            w.logged, w.logged_at = signature, now
            log("action", "road " .. act.road_id .. " is waiting "
                .. (kind == "towns" and ("for possible town site " .. table.concat(w.ids, ", ") .. " to clear")
                    or "for changing terrain to settle") .. "; nothing was written, next automatic attempt in "
                .. (w.retry_at - now) .. " s (" .. tostring(err.code) .. ")")
        end
        release_zero(act, err, kind == "towns" and "waiting_towns" or "terrain_changed", true)
        notify(act.road_id)
    end

    -- Terrain that differs from the survey, with nothing written: survey and plan
    -- again as a new cycle, a bounded number of times per endpoint revision.
    local function replan(act, err)
        if self.active ~= act then return end
        local w = wait_entry(act.road_id, act.from_revision)
        if w.replans >= MAX_REPLANS then return finish_waiting(act, err, "terrain", nil) end
        w.replans = w.replans + 1
        attach_attempted(act, err)
        end_cycle(act)
        release_zero(act, err, "replanned", true)
        log("action", "road " .. act.road_id .. " terrain changed after the survey (" .. tostring(err.reason)
            .. "); planning again (" .. w.replans .. " of " .. MAX_REPLANS .. ")")
        notify(act.road_id)
        local road_id, actor, claims = act.road_id, act.actor, copy(act.base_claims)
        pcall(ops.after, 0, function()
            local id, err = self:extend(road_id, actor, {claims = claims})
            if id then return end
            if type(err) == "table" and err.code == "busy" then
                -- Another job holds the slot: try again later.
                local w = wait_entry(road_id, act.from_revision)
                w.retry_at = w.retry_at or ops.now() + WAIT_BACKOFF[1]
            else
                log("warning", "road " .. road_id .. " could not plan again after the terrain changed: "
                    .. tostring(err and err.code) .. ": " .. tostring(err and err.reason))
            end
        end)
    end

    -- Seconds-clock time before which automatic growth must not start this road.
    function self:wait_until(road_id, revision)
        local w = waits[road_id]
        if w and w.revision == revision then return w.retry_at end
        return nil
    end
    local function finish_uncertain(act, err, writes)
        if self.active ~= act then return end
        end_cycle(act)
        mark_uncertain(act, err, writes)
        notify(act.road_id)
    end

    local function later(act, fn, delay)
        local token = act.token
        local ok, why = pcall(ops.after, delay or 0, function()
            if current(act, token) then fn() end
        end)
        if not ok then
            local err = error_result("survey_failed", "cannot schedule growth work: " .. tostring(why))
            if act.builder_entered then finish_uncertain(act, err) else finish_zero(act, err) end
        end
    end

    local function set_stage(act, stage)
        local now = ops.now()
        act.timings[act.stage] = (act.timings[act.stage] or 0) + math.max(0, now - act.stage_at)
        act.stage, act.stage_at = stage, now
    end

    local next_attempt, next_bridge, next_short, next_track, next_dock

    local function record_attempt(act, outcome, err)
        local a = act.attempt or {}
        act.log[#act.log + 1] = {kind = a.kind, mode = a.mode, approach_id = a.approach_id, length = a.length, outcome = outcome, reason = err and err.reason,
            partial = a.partial or nil, position = err and copy(err.position), chunks_new = act.attempt_chunks or 0,
            expansions = act.attempt_expansions or 0}
        act.last_error = err
        act.outcomes[#act.outcomes + 1] = outcome
    end
    local function attempt_failed(act, err)
        if act.attempt and act.attempt.kind == "bridge" then
            act.bridge.routes[#act.bridge.routes + 1] = {landing = copy(act.attempt.candidate.landing), code = err.code,
                reason = err.reason, expansions = act.attempt_expansions}
            act.bridge.used_expansions = act.bridge.used_expansions + act.attempt_expansions
            act.bridge.remaining_expansions = BRIDGE_EXPANSIONS - act.bridge.used_expansions
            record_attempt(act, err.code, err)
            if err.code ~= "bounded_no_route" and err.code ~= "expansion_budget" and err.code ~= "invalid_endpoint"
                and err.code ~= "composition_failed" and err.code ~= "road_overlap" then return finish_zero(act, err) end
            act.search = nil
            return later(act, function() next_bridge(act) end, 0)
        end
        if act.attempt and act.attempt.kind == "dock" then
            act.dock.routes[#act.dock.routes + 1] = {landing = copy(act.attempt.candidate.landing), code = err.code,
                reason = err.reason, expansions = act.attempt_expansions}
            act.dock.used_expansions = act.dock.used_expansions + act.attempt_expansions
            act.dock.remaining_expansions = DOCK_EXPANSIONS - act.dock.used_expansions
            record_attempt(act, err.code, err)
            if err.code ~= "bounded_no_route" and err.code ~= "expansion_budget" and err.code ~= "invalid_endpoint"
                and err.code ~= "composition_failed" and err.code ~= "road_overlap" then return finish_zero(act, err) end
            act.search = nil
            return later(act, function() next_dock(act) end, 0)
        end
        if act.attempt and act.attempt.kind == "track" then
            record_attempt(act, err.code, err)
            if err.code ~= "bounded_no_route" and err.code ~= "expansion_budget" and err.code ~= "invalid_endpoint"
                and err.code ~= "composition_failed" and err.code ~= "road_overlap" then return finish_zero(act, err) end
            act.search = nil
            act.track.reason = err.code
            return later(act, function() next_dock(act) end, 0)
        end
        if not RETRYABLE_LAND[err.code] then
            record_attempt(act, err.code, err)
            return finish_zero(act, err)
        end
        if act.attempt and act.attempt.kind == "short" then
            act.search, act.goals = nil, nil
            record_attempt(act, err.code, err)
            return later(act, function() next_short(act) end, 0)
        end
        act.survey, act.search, act.terrain = nil, nil, nil
        record_attempt(act, err.code, err)
        later(act, function() next_attempt(act) end, 0)
    end

    local function all_failed(act)
        local err = act.last_error or error_result("bounded_no_route", "no directional target produced a road")
        local only_budget = #act.outcomes > 0
        for _, outcome in ipairs(act.outcomes) do if not BUDGET[outcome] then only_budget = false end end
        if only_budget and act.agg.expansions >= MAX_EXPANSIONS then
            err = error_result("expansion_budget", "the cycle used its shared budget of " .. MAX_EXPANSIONS
                .. " search expansions", {limit = MAX_EXPANSIONS, observed = act.agg.expansions})
        end
        finish_zero(act, err)
    end

    local function publish(act, metrics)
        local sid = act.segment_id
        local record = act.record
        -- Exact readback of the new seam, then the saved result, then the registry.
        local terminal = record.completion and record.completion.kind == "port"
        local good, rerr
        if terminal then
            good, rerr = check_seam(record.start_seam, act.start_owner)
            if good then good, rerr = verify_terminal(record.verification, act.owner) end
        else
            good, rerr = check_seam(record.next_seam, act.owner)
            if good and (record.bridge or record.track and record.verification) then
                good, rerr = verify_terminal(record.verification, act.owner)
            end
        end
        record.build = {writes = metrics and metrics.writes, pause_seconds = metrics and metrics.pause_seconds}
        if not good then
            record.state = "built"; record.seam_status = "mismatch"
            store:save_record(record)
            return finish_uncertain(act, error_result("seam_unverified", "the constructed seam differs from its intended state: "
                .. tostring(rerr and rerr.reason), {position = rerr and rerr.position}), "all")
        end
        record.state = "built"; record.seam_status = "verified"
        local bytes, save_err = store:save_record(record)
        if not bytes then
            return finish_uncertain(act, error_result("storage_failed", "the segment result could not be saved: "
                .. tostring(save_err.reason)), "all")
        end
        -- Only a verified final attachment is "connected"; a waypoint or a
        -- directional segment is never reported as arrival.
        local attempt = act.attempt or {}
        local result = terminal and "port" or attempt.kind ~= "destination" and "directional"
            or (attempt.mode == "final" and "connected" or "partial_progress")
        if result == "connected" then
            local att = act.attachment
            local called, verified, why = false, nil, nil
            if att and type(att.verify) == "function" then
                called, verified, why = pcall(att.verify, att, {plan = act.plan, endpoint = copy(record.next_seam.endpoint)})
            end
            if not called or not verified then
                return finish_uncertain(act, error_result("attachment_unverified", "the final attachment could not be verified"
                    .. " after construction: " .. tostring(type(why) == "table" and why.reason or why or "no verifier")), "all")
            end
        end
        local ended
        local updated, update_err = store:update(function(d)
            local road = d.roads[act.road_id]
            if not road or road.state ~= "building" or not road.pending or road.pending.segment_id ~= sid
                or road.revision ~= act.from_revision then
                return nil, error_result("stale_revision", "the endpoint revision changed before publication")
            end
            local e = d.segs[sid]
            e.state = "built"; e.writes = "all"; e.bytes = bytes
            d.claims["endpoint:" .. act.road_id .. ":" .. act.from_revision] = nil
            for _, claim in pairs(d.claims) do
                if claim.segment_id == sid then claim.state = "held" end
            end
            road.revision = road.revision + 1
            road.endpoint = copy(terminal and record.completion.location or record.next_seam.endpoint)
            road.local_heading = terminal and record.completion.heading or record.next_seam.heading
            road.last_segment_id = sid; road.state = "open"; road.pending = nil; road.stop = nil
            road.activation = "needs_departure"
            if terminal then
                road.state = "terminal"; road.activation = "consumed"
                road.completion = copy(record.completion)
                ended = {revision = road.revision, endpoint = copy(road.endpoint), local_heading = road.local_heading, kind = "terminal"}
            end
            if result == "connected" then
                local dest = attempt.descriptor
                road.state = "connected"
                road.connected = {kind = dest.kind, id = dest.id, approach_id = dest.approach_id, revision = dest.revision, segment_id = sid,
                    junction = act.joined and act.joined.junction or nil}
                -- An end-to-end road join ends both unfinished endpoints in the same
                -- registry update. A T join leaves the target road as it was.
                local j = act.joined
                local target = j and j.junction == "end" and d.roads[j.road_id] or nil
                if target and target.revision == j.revision and (target.state == "open" or target.state == "stopped") then
                    target.state = "connected"; target.stop = nil
                    target.connected = {kind = "road", id = act.road_id, approach_id = sid, segment_id = sid, junction = "end"}
                end
            end
            push_attempt(road, act, "built", nil, result)
            return true
        end)
        if not updated then
            -- Never advance optimistically: the old building intent stays reserved.
            return finish_uncertain(act, error_result("storage_failed", "the new endpoint could not be saved: "
                .. tostring(update_err.reason)), "all")
        end
        if waits[act.road_id] then waits[act.road_id] = nil; wait_count = wait_count - 1 end
        end_cycle(act)
        notify(act.road_id)
        road_ended(act.road_id, ended)
        -- Roadside buildings (#197): a leg that was just built, never a failed or port result.
        -- The hook can never change the road outcome, so an error is logged and dropped.
        if ops.on_segment_built and result ~= "port" then
            local called, why = pcall(ops.on_segment_built, act.road_id, sid)
            if not called then log("warning", "segment hook failed: " .. tostring(why)) end
        end
    end

    local function builder_done(act, token, err, metrics)
        if not current(act, token) then return end
        act.builder = nil
        if not err then return publish(act, metrics) end
        if err.code == "partial_build" then return finish_uncertain(act, err, "some") end
        if err.code == "towns_busy" and type(err.hold) == "table" and #err.hold > 0 then
            return finish_waiting(act, err, "towns", err.hold)
        end
        if err.code == "stale_plan" and err.cause == "terrain_changed" then return replan(act, err) end
        if ZERO_WRITE[err.code] then return finish_zero(act, err) end
        return finish_uncertain(act, err, "unknown")
    end

    -- The synchronous preflight immediately before the single build.
    local function start_builder(act)
        local sid = act.segment_id
        set_stage(act, "preflight")
        local road = store:road(act.road_id)
        if not road or road.state ~= "building" or not road.pending or road.pending.segment_id ~= sid
            or road.revision ~= act.from_revision then
            return finish_zero(act, error_result("stale_revision", "the endpoint revision or pending intent changed"))
        end
        if not store:claim("endpoint:" .. act.road_id .. ":" .. act.from_revision) then
            return finish_zero(act, error_result("claim_missing", "the source claim is missing"))
        end
        for _, claim in ipairs(act.claims) do
            local stored = store:claim(claim.id)
            if not stored or stored.segment_id ~= sid then
                return finish_zero(act, error_result("claim_conflict", "claim " .. claim.id .. " is no longer held by this segment"))
            end
        end
        if act.attachment and type(act.attachment.recheck) == "function" then
            local called, fresh, why = pcall(act.attachment.recheck, act.attachment, copy(act.attempt.descriptor))
            if not called or not fresh then
                return finish_zero(act, error_result("stale_destination", "the destination changed or can no longer be attached: "
                    .. tostring(type(why) == "table" and why.reason or why or fresh)))
            end
        end
        local good, why = check_seam(act.patch, act.start_owner)
        if not good then return finish_zero(act, why) end
        local token = act.token
        act.builder_entered = true
        set_stage(act, "building")
        local town_guard = ops.towns and ops.towns:new_guard() or nil
        local function guard(plan)
            if town_guard then local verdict, why = town_guard(plan); if verdict ~= "ok" then return verdict, why end end
            if act.attachment and type(act.attachment.guard) == "function" then return act.attachment:guard(plan) end
            return "ok"
        end
        local started, builder, build_err = pcall(ops.start_build, act.plan, function(err, metrics)
            builder_done(act, token, err, metrics)
        end, guard)
        if not started then build_err = error_result("build_failed", "construction startup failed: " .. tostring(builder)); builder = nil end
        if not builder then
            act.builder_entered = false
            return finish_zero(act, build_err or error_result("build_failed", "construction could not start"))
        end
        act.builder = builder
    end

    local function commit(act)
        local plan, sid = act.plan, act.segment_id
        set_stage(act, "saving")
        local interval = ops.save_interval()
        if type(interval) ~= "number" or interval ~= interval or interval > 60 then
            return finish_zero(act, error_result("storage_failed",
                "the server map save interval is too long to guarantee durability before construction"))
        end
        -- Footprint of what is about to be built, and complete coverage of it.
        local terminal = type(plan) == "table" and plan.version == 4
        local bridge = type(plan) == "table" and plan.version == 5
        local tracked = type(plan) == "table" and plan.version == 6
        -- A direct dock or bridge approach is the seam endpoint alone.
        local minimum = 3
        if terminal then minimum = plan.dock and plan.dock.geometry.version == 2 and 1 or 2 end
        if bridge then
            local g = type(plan.bridge) == "table" and plan.bridge.geometry
            minimum = type(g) == "table" and g.kind == "direct" and 1 or 2
        end
        if tracked then minimum = 1 end
        if type(plan) ~= "table" or (plan.version ~= 3 and not terminal and not bridge and not tracked) or type(plan.centerline) ~= "table"
            or type(plan.writes) ~= "table" or type(plan.expectations) ~= "table"
            or #plan.centerline < minimum then
            return attempt_failed(act, error_result("segment_too_short", "a continuation needs at least two edges to carry a seam"))
        end
        if (terminal or bridge or tracked) and (type(plan.request) ~= "table" or not equal(plan.request.start_seam, act.patch)) then
            return attempt_failed(act, error_result("seam_changed", "terminal approach does not preserve the source seam"))
        end
        if bridge and (not ops.bridge_geometry or type(plan.bridge.far) ~= "table"
            or not act.attempt or act.attempt.kind ~= "bridge"
            or not equal(plan.bridge.geometry.landing, act.attempt.candidate.landing)) then
            return attempt_failed(act, error_result("invalid_geometry", "bridge plan does not match its candidate"))
        end
        if tracked and (type(plan.track) ~= "table" or not act.attempt or act.attempt.kind ~= "track") then
            return attempt_failed(act, error_result("invalid_geometry", "track plan does not match its attempt"))
        end
        -- A bridge or track candidate that cannot be committed (geometry, footprint size or
        -- far-step seam) is this candidate's failure only; it happens before any
        -- reservation or write, so the next candidate or the dock may still run.
        local function candidate_failed(err)
            if not bridge and not tracked then return attempt_failed(act, err) end
            local e = copy(err)
            e.reason = (e.reason or e.code) .. " (" .. tostring(e.code) .. ")"
            e.code = "composition_failed"
            return attempt_failed(act, e)
        end
        local list, extra = source_surfaces(plan)
        if not list then return candidate_failed(extra) end
        local summary, ferr = footprint_summary(list)
        if not summary then return candidate_failed(ferr) end
        if #extra > 0 then summary.extra = extra end
        local arrival, arrival_err = attachment_nodes(plan)
        if arrival_err then return attempt_failed(act, arrival_err) end
        local ids, cerr = store:collect(summary.bounds)
        if not ids then return finish_zero(act, cerr) end
        local mask, merr = obstacle_mask(ids, summary.bounds, act.allowed or seam_columns(act.patch))
        if not mask then return finish_zero(act, merr) end
        for _, p in ipairs(list) do
            if mask[key2(p)] then
                return attempt_failed(act, error_result("road_overlap", "the segment overlaps stored road " .. mask[key2(p)],
                    {position = {x = p.x, y = p.y, z = p.z}}))
            end
        end
        for _, w in ipairs(plan.writes) do
            if mask[w.x .. ":" .. w.z] then
                return attempt_failed(act, error_result("road_overlap", "a write overlaps stored road " .. mask[w.x .. ":" .. w.z],
                    {position = {x = w.x, y = w.y, z = w.z}}))
            end
        end
        -- Intended final seam from exact pre-write states plus the plan's writes.
        local snapshot, serr = capture_snapshot(plan)
        if not snapshot then return attempt_failed(act, serr) end
        local derived, verification, completion, derr
        if bridge then
            verification, derr = bridge_verification(plan, snapshot)
            if not verification then return candidate_failed(derr) end
            -- The next seam comes from the far step alone. Deck writes are
            -- dropped and no deck column appears among its source surfaces.
            local far = plan.bridge.far
            local edge = raster.segment(far.centerline[1], far.centerline[2])
            if not edge then return candidate_failed(error_result("invalid_geometry", "bridge far edge cannot be rasterized")) end
            local writes = {}
            for _, w in ipairs(plan.writes) do if w.kind ~= "deck" then writes[#writes + 1] = w end end
            derived, derr = seam.derive(raster, {version = 5, centerline = copy(far.centerline), headings = copy(far.headings),
                expectations = plan.expectations, writes = writes}, edge.columns, snapshot, ops.classify)
            if not derived and derr.cause == "terrain_changed" then return replan(act, derr) end
            if not derived then return candidate_failed(derr) end
            if act.bridge then
                act.bridge.used_expansions = act.bridge.used_expansions + act.attempt_expansions
                act.bridge.remaining_expansions = BRIDGE_EXPANSIONS - act.bridge.used_expansions
                act.bridge.landing = copy(plan.bridge.geometry.landing)
                act.bridge.far = copy(far.centerline[1])
                act.bridge.routes[#act.bridge.routes + 1] = {landing = copy(plan.bridge.geometry.landing), code = "composed",
                    expansions = act.attempt_expansions}
            end
        elseif tracked then
            -- As for a bridge, the next seam comes from the far road alone (the last two of its edges).
            local far = plan.track.far
            local columns = track_far_columns(far)
            if not columns then return candidate_failed(error_result("invalid_geometry", "track far road cannot be rasterized")) end
            -- Footbridge planks are not part of the far road's source: as for a bridge, they are left out.
            local writes = {}
            for _, w in ipairs(plan.writes) do if w.kind ~= "deck" then writes[#writes + 1] = w end end
            derived, derr = seam.derive(raster, {version = 6, centerline = copy(far.centerline), headings = copy(far.headings),
                expectations = plan.expectations, writes = writes}, columns, snapshot, ops.classify)
            if not derived and derr.cause == "terrain_changed" then return replan(act, derr) end
            if not derived then return candidate_failed(derr) end
            local stats = ops.track.stats(plan.track.path)
            act.track.length, act.track.climb, act.track.deck = stats.length, stats.climb, stats.deck
            if stats.deck > 0 then verification, derr = track_verification(plan, snapshot) end
            if stats.deck > 0 and not verification then return candidate_failed(derr) end
        elseif terminal then
            verification, derr = terminal_verification(plan, snapshot)
            if not verification then return attempt_failed(act, derr) end
            local d = plan.dock.geometry
            completion = {kind = "port", location = {x = d.landing.x + (d.length - 1) * d.direction.x,
                y = d.deck_y, z = d.landing.z + (d.length - 1) * d.direction.z},
                heading = d.arrival_heading, segment_id = sid}
            if act.dock then
                act.dock.used_expansions = act.dock.used_expansions + act.attempt_expansions
                act.dock.remaining_expansions = DOCK_EXPANSIONS - act.dock.used_expansions
                act.dock.landing = copy(d.landing)
                act.dock.tip = copy(completion.location)
                act.dock.routes[#act.dock.routes + 1] = {landing=copy(d.landing), code="composed", expansions=act.attempt_expansions}
            end
        else
            derived, derr = seam.derive(raster, plan, list, snapshot, ops.classify)
            if not derived and derr.cause == "terrain_changed" then return replan(act, derr) end
            if not derived then return attempt_failed(act, derr) end
        end
        record_attempt(act, "composed", nil)
        local record = {schema = 1, kind = "segment", id = sid, road_id = act.road_id,
            origin_op_id = act.origin_op_id, sequence = act.sequence, from_revision = act.from_revision,
            owner = act.owner, geometry_version = 1, policy_version = 1,
            centerline = copy(plan.centerline), headings = copy(plan.headings),
            start_seam = copy(act.patch), next_seam = derived, footprint = summary,
            -- Construction retains its full evidence in act.plan. Persist only
            -- the geometry needed to identify the dock; the bounded post-build
            -- verification below is not a copy of the broad-water preflight.
            dock = terminal and {version = plan.dock.geometry.version, material = plan.dock.geometry.material,
                width = plan.dock.geometry.width, deck_start_row = plan.dock.geometry.deck_start_row,
                broad_water_row = plan.dock.geometry.broad_water_row, water_y = plan.dock.geometry.water_y,
                deck_y = plan.dock.geometry.deck_y, first_water_row = plan.dock.geometry.first_water_row,
                length = plan.dock.geometry.length, landing = copy(plan.dock.geometry.landing),
                direction = copy(plan.dock.geometry.direction), arrival_heading = plan.dock.geometry.arrival_heading} or nil,
            -- A bridge keeps only what identifies it; the deck is in footprint.extra.
            bridge = bridge and {version = 1, kind = plan.bridge.geometry.kind, material = plan.bridge.geometry.material,
                landing = copy(plan.bridge.geometry.landing), direction = copy(plan.bridge.geometry.direction),
                heading = plan.bridge.geometry.heading, deck_y = plan.bridge.geometry.deck_y,
                deck_start_row = plan.bridge.geometry.deck_start_row, length = plan.bridge.geometry.length,
                far = copy(plan.bridge.far)} or nil,
            track = tracked and {version = 1, path = copy(plan.track.path), far = copy(plan.track.far)} or nil,
            completion = completion,
            verification = verification,
            destination = act.attempt.kind == "destination" and {kind = act.attempt.descriptor.kind,
                id = act.attempt.descriptor.id, approach_id = act.attempt.approach_id, mode = act.attempt.mode,
                revision = act.attempt.descriptor.revision, position = copy(act.attempt.descriptor.position)} or nil,
            partial = act.attempt.partial or nil,
            attachment = arrival, attempts = copy(act.log), aggregate = copy(act.agg),
            writes = #plan.writes, state = "prepared", created_at = store:now()}
        local bytes, save_err = store:save_record(record)
        if not bytes then return finish_zero(act, save_err) end
        act.record = record
        -- One registry update reserves the segment, its source and every
        -- destination-side claim together before any world write.
        local reserved, reserve_err = store:update(function(d)
            local road = d.roads[act.road_id]
            if not road or road.state ~= "planning" or not road.pending or road.pending.segment_id ~= sid
                or road.revision ~= act.from_revision then
                return nil, error_result("stale_revision", "the endpoint revision changed before reservation")
            end
            local claims = {}
            claims["endpoint:" .. act.road_id .. ":" .. act.from_revision] = {kind = "endpoint", side = "source"}
            for _, claim in ipairs(act.claims) do claims[claim.id] = {kind = claim.kind, side = claim.side or "destination"} end
            for id, claim in pairs(claims) do
                local existing = d.claims[id]
                if existing then
                    return nil, error_result("claim_conflict", "claim " .. id .. " is already held by " .. tostring(existing.road_id),
                        {claim = id, holder = existing.road_id})
                end
                claim.road_id = act.road_id; claim.segment_id = sid; claim.state = "pending"
                d.claims[id] = claim
            end
            road.state = "building"
            road.pending = {segment_id = sid, from_revision = act.from_revision, sequence = act.sequence,
                writes = "unknown", state = "building"}
            road.segments[#road.segments + 1] = sid
            d.segs[sid] = {road_id = act.road_id, kind = "segment", state = "building", writes = "unknown",
                cells = copy(summary.cells), bounds = copy(summary.bounds), bytes = bytes}
            return true
        end)
        if not reserved then return finish_zero(act, reserve_err) end
        set_stage(act, "durability_wait")
        later(act, function() start_builder(act) end, math.min(interval, 60) + 1)
    end

    local function compose_route(act, route)
        set_stage(act, "composing")
        local config = copy(act.config.composition)
        config.seam_access, config.seam_has_timer = access, ops.has_timer
        local unavailable = load_seam(act.patch)
        if unavailable then return attempt_failed(act, unavailable) end
        local ok, plan, why = pcall(ops.compose, act.terrain, route, config)
        if not ok then why = error_result("composition_exception", "plan composition failed: " .. tostring(plan)); plan = nil end
        if not plan then return attempt_failed(act, why or error_result("composition_failed", "route composition failed")) end
        act.plan = plan
        act.owner = act.terrain.owner or OWNER
        act.terrain, act.search, act.survey = nil, nil, nil
        commit(act)
    end

    local next_goal
    local function search_slice(act)
        local started = ops.now()
        -- A track search may read footbridge nodes: its tiles are loaded afresh in each slice, and a tile
        -- that fails to load only leaves those nodes unread.
        if act.attempt.kind == "track" then act.dock_loaded = {} end
        local ok, result = pcall(act.search.step, act.search, {max_expansions = 1000, deadline = started + 0.005}, ops.now)
        if act.attempt.kind == "track" then act.dock_load_failed = nil end
        if not ok or type(result) ~= "table" then
            return attempt_failed(act, error_result("invalid_config", "planner step failed: " .. tostring(result)))
        end
        local metrics = result.metrics or {}
        local delta = math.max(0, (metrics.expansions or 0) - (act.search_expansions or 0))
        act.search_expansions = metrics.expansions or 0
        act.attempt_expansions = act.attempt_expansions + delta
        act.agg.expansions = act.agg.expansions + delta
        if act.attempt.kind == "fallback" then act.land_expansions = act.land_expansions + delta end
        if act.attempt.kind == "short" then act.short.used_expansions = act.short.used_expansions + delta end
        if act.attempt.kind == "track" then
            act.track.used_expansions = act.track.used_expansions + delta
            act.track.remaining_expansions = TRACK_EXPANSIONS - act.track.used_expansions
        end
        if result.status == "running" then return later(act, function() search_slice(act) end, 0) end
        if result.status == "succeeded" then
            act.attempt.partial = result.route and result.route.partial or nil
            return compose_route(act, result.route)
        end
        if result.status == "cancelled" then return finish_zero(act, error_result("cancelled", "search cancelled"), "cancelled") end
        local err = result.error or error_result("bounded_no_route", "planner did not produce a route")
        -- An exhausted per-attempt allowance fails this attempt only; the
        -- next attempt (and the reserved fallback) still has its share.
        if act.goals and (err.code == "bounded_no_route" or err.code == "expansion_budget") then
            act.goal_error = err
            return later(act, function() next_goal(act) end, 0)
        end
        attempt_failed(act, err)
    end

    -- Validated destination-side claims of an attachment; `held` claims are
    -- already counted against the per-cycle cap.
    local function claim_list(list, held)
        local claims = {}
        for _, claim in ipairs(list or {}) do
            if type(claim) ~= "table" or type(claim.id) ~= "string" or claim.id == "" or #claim.id > 256
                or type(claim.kind) ~= "string" then
                return nil, error_result("attachment_rejected", "the attachment claims are invalid")
            end
            if held + #claims >= MAX_CLAIMS_PER_CYCLE then
                return nil, error_result("attachment_rejected", "the attachment needs " .. #list .. " claims on top of " .. held
                    .. " already held in this cycle; the cap is " .. MAX_CLAIMS_PER_CYCLE .. " per cycle",
                    {limit = MAX_CLAIMS_PER_CYCLE, observed = held + #list})
            end
            claims[#claims + 1] = {id = claim.id, kind = claim.kind, side = claim.side or "destination"}
        end
        return claims
    end

    -- Goals of one directional attempt: the target and lattice-aligned sideways
    -- offsets, nearest first. They share the survey and obstacle masks. Near
    -- offsets stay inside the survey's 32-node margin. Wider ones (#166) are kept
    -- only when the surveyed bounds cover them with GOAL_MARGIN to spare. Every
    -- goal must advance at least MIN_ADVANCE along the preferred direction.
    local function directional_goals(act, terrain)
        local a, start = act.attempt, act.patch.endpoint
        if a.kind ~= "fallback" and a.kind ~= "short" then return {{x = a.target.x, z = a.target.z}} end
        local dx, dz = a.target.x - start.x, a.target.z - start.z
        local side_x, side_z = 0, 0
        if math.abs(dx) >= math.abs(dz) then side_z = 1 else side_x = 1 end
        local pref, b = act.road.preferred, terrain.bounds
        local goals = {}
        for _, offset in ipairs(policy.offsets(a.length)) do
            local g = {x = a.target.x + side_x * offset, z = a.target.z + side_z * offset}
            local covered = true
            if math.abs(offset) > policy.NEAR_MAX then
                covered = type(b) == "table" and g.x - GOAL_MARGIN >= b.min_x and g.x + GOAL_MARGIN <= b.max_x
                    and g.z - GOAL_MARGIN >= b.min_z and g.z + GOAL_MARGIN <= b.max_z
            end
            if covered and (g.x - start.x) * pref.x + (g.z - start.z) * pref.z >= policy.MIN_ADVANCE then
                g.wide = math.abs(offset) > policy.NEAR_MAX or nil
                goals[#goals + 1] = g
            end
        end
        return goals
    end

    local function resolve_and_search(act, terrain)
        set_stage(act, "waiting_towns")
        local waited_from = ops.now()
        local function proceed()
            local wrapped = terrain
            if ops.towns then
                if ops.towns:writer() then
                    if ops.now() - waited_from >= WRITER_WAIT then
                        return attempt_failed(act, error_result("towns_busy", "Towns kept writing terrain for " .. WRITER_WAIT .. " seconds"))
                    end
                    return later(act, proceed, 1)
                end
                local b = terrain.bounds
                -- Only the selected destination's exact exit rows are named; every
                -- exclusion stays masked.
                local rects, second = ops.towns:overlay({x1 = b.min_x, z1 = b.min_z, x2 = b.max_x, z2 = b.max_z}, nil, nil,
                    act.attachment and act.attachment.approaches or nil)
                if not rects then return attempt_failed(act, second) end
                note_holds(act, second)
                wrapped = ops.wrap_terrain(terrain, rects)
            end
            local unmasked = wrapped
            wrapped = mask_terrain(wrapped, act.mask)
            if act.attachment and type(act.attachment.wrap_terrain) == "function" then
                wrapped = act.attachment:wrap_terrain(wrapped)
            end
            act.terrain = wrapped
            if act.attempt.kind == "fallback" and not act.dock_terrain then
                act.dock_terrain, act.dock_mask, act.dock_unmasked = wrapped, act.mask, unmasked
            end
            set_stage(act, "resolving")
            local start = act.patch.endpoint
            local request
            local att = act.attachment
            if act.attempt.mode == "final" and att and type(att.endpoint) == "function" then
                -- The provider resolves its own goal (a landing and connector) from the
                -- surveyed terrain; a refusal falls back with zero writes.
                local called, arrival, arrival_err = pcall(att.endpoint, att, wrapped,
                    {start = copy(start), heading = act.patch.heading})
                if not called then
                    return attempt_failed(act, error_result("attachment_failed", "the attachment provider raised an error: " .. tostring(arrival)))
                end
                if type(arrival) ~= "table" or type(arrival.goal) ~= "table" or type(arrival.headings) ~= "table"
                    or type(arrival.goal.resolved) ~= "table" then
                    return attempt_failed(act, error_result(type(arrival_err) == "table" and arrival_err.code or "attachment_rejected",
                        type(arrival_err) == "table" and arrival_err.reason or "the destination arrival was rejected",
                        {position = type(arrival_err) == "table" and copy(arrival_err.position) or nil}))
                end
                -- A provider that only learns its exact join once the terrain is
                -- surveyed (a road junction) names its claims and the road it
                -- joins here; they are reserved with the segment like any other.
                local more, why_claims = claim_list(arrival.claims, #act.claims)
                if not more then return attempt_failed(act, why_claims) end
                for _, claim in ipairs(more) do act.claims[#act.claims + 1] = claim end
                if arrival.joined ~= nil then
                    local j = arrival.joined
                    if type(j) ~= "table" or type(j.road_id) ~= "string" or type(j.revision) ~= "number"
                        or (j.junction ~= "end" and j.junction ~= "t") then
                        return attempt_failed(act, error_result("attachment_invalid", "the attachment names an invalid joined road"))
                    end
                    act.joined = {road_id = j.road_id, revision = j.revision, junction = j.junction}
                end
                local goal = copy(arrival.goal.resolved)
                request = {start = copy(start), goal = goal, start_heading = act.patch.heading, start_seam = copy(act.patch),
                    goal_attachment = {version = 1, headings = copy(arrival.headings),
                        kind = act.attempt.descriptor.kind == "village" and "village" or nil},
                    provenance = {start = {origin = "growth_seam", requested = {x = start.x, y = start.y + 0.5, z = start.z},
                            ground = copy(start), resolved = copy(start)},
                        goal = copy(arrival.goal)}}
            else
                act.goals = directional_goals(act, wrapped)
                act.goal_index, act.goal_error, act.endpoint_error, act.water_error = 0, nil, nil, nil
                return next_goal(act)
            end
            local planner_config = {weights = act.config.planner.weights, road_material = act.config.planner.road_material,
                max_expansions = act.allowance, seam_access = access, seam_has_timer = ops.has_timer}
            local unavailable = load_seam(act.patch)
            if unavailable then return attempt_failed(act, unavailable) end
            local made, search, serr = pcall(ops.new_planner, wrapped, request, planner_config)
            if not made then serr = error_result("invalid_config", "planner creation failed: " .. tostring(search)); search = nil end
            if not search then return attempt_failed(act, serr or error_result("invalid_config", "planner could not start")) end
            act.search = search
            act.search_expansions = 0
            set_stage(act, "searching")
            search_slice(act)
        end
        proceed()
    end

    -- A valid nominal goal retains its original full allowance. If it cannot
    -- be used as an endpoint, alternatives share the remaining allowance.
    next_goal = function(act)
        act.goal_index = act.goal_index + 1
        local target = act.goals[act.goal_index]
        if not target then
            local err = act.goal_error or act.endpoint_error
                or error_result("bounded_no_route", "no suitable directional target")
            local observed = act.water_error or act.endpoint_error
            if act.goal_error and observed and observed ~= act.goal_error then
                err = copy(err)
                err.reason = (err.reason or err.code) .. "; " .. observed.reason
            elseif not act.goal_error and act.water_error and act.endpoint_error ~= act.water_error then
                err = copy(err)
                err.reason = (err.reason or err.code) .. "; " .. act.water_error.reason
            end
            return attempt_failed(act, err)
        end
        local ok, col = pcall(act.terrain.get_column, target.x, target.z)
        if not ok or type(col) ~= "table" or col.status ~= "ok" or not integer(col.ground_y) then
            local status = ok and type(col) == "table" and col.status or "unknown"
            local label = act.goal_index == 1 and "nominal target" or "alternate target"
            local observed = error_result("invalid_endpoint", label .. " is " .. tostring(status or "unknown")
                .. (type(col) == "table" and col.reason and (": " .. col.reason) or ""), {position = copy(target)})
            if not act.endpoint_error then act.endpoint_error = observed end
            if status == "water" and not act.water_error then act.water_error = observed end
            return next_goal(act)
        end
        local remaining = act.allowance - act.attempt_expansions
        if remaining < 1 then
            return attempt_failed(act, error_result("expansion_budget", "directional search expansion allowance exhausted",
                {limit = act.allowance, observed = act.attempt_expansions}))
        end
        local start = act.patch.endpoint
        local goal = {x = target.x, y = col.ground_y, z = target.z}
        local request = {start = copy(start), goal = goal, start_heading = act.patch.heading, start_seam = copy(act.patch),
            provenance = {start = {origin = "growth_seam", requested = {x = start.x, y = start.y + 0.5, z = start.z},
                    ground = copy(start), resolved = copy(start)},
                goal = {requested = {x = goal.x, y = goal.y + 0.5, z = goal.z}, ground = copy(goal), resolved = copy(goal)}}}
        -- Near goals share the remaining allowance exactly as before #166, ignoring the
        -- wide goals; wide goals only use what the near goals left over. A short target's
        -- nominal goal (#166) keeps half the allowance when alternatives follow, so that a
        -- dry but unreachable nominal goal does not end the attempt; 96/64 keep the full
        -- allowance and no lateral search once the nominal search has started.
        local count = #act.goals - act.goal_index + 1
        if not target.wide then
            count = 0
            for j = act.goal_index, #act.goals do if not act.goals[j].wide then count = count + 1 end end
        end
        local allowance
        if act.goal_index == 1 then
            allowance = remaining
            if act.attempt.kind == "short" and #act.goals > 1 then allowance = math.floor(remaining / 2) end
        else
            allowance = math.floor(remaining / count)
        end
        allowance = math.max(1, allowance)
        local config = {weights = act.config.planner.weights, road_material = act.config.planner.road_material,
            max_expansions = allowance, seam_access = access, seam_has_timer = ops.has_timer,
            -- #176: long and waypoint targets may end where the survey ends; short ones anywhere sound.
            partial = act.attempt.kind == "short" and "any" or "escape"}
        local unavailable = load_seam(act.patch)
        if unavailable then return attempt_failed(act, unavailable) end
        local made, search, err = pcall(ops.new_planner, act.terrain, request, config)
        if not made then return attempt_failed(act, error_result("invalid_config", "planner creation failed: " .. tostring(search))) end
        if not search then
            if type(err) == "table" and err.code == "blocked_destination" then
                if type(err.reason) == "string" and err.reason:find("water", 1, true) and not act.water_error then
                    act.water_error = err
                end
                act.goal_error = err
                return later(act, function() next_goal(act) end, 0)
            end
            return attempt_failed(act, err or error_result("invalid_config", "planner could not start"))
        end
        if act.goal_index == 1 and act.attempt.kind ~= "short" then act.goals = nil end
        act.search, act.search_expansions = search, 0
        set_stage(act, "searching")
        search_slice(act)
    end

    local function poll_survey(act)
        local ok, result = pcall(act.survey.status, act.survey)
        if not ok or type(result) ~= "table" then
            return attempt_failed(act, error_result("survey_failed", "survey status failed: " .. tostring(result)))
        end
        if result.status == "running" then return later(act, function() poll_survey(act) end, 0.1) end
        if result.status == "cancelled" then
            return finish_zero(act, result.error or error_result("cancelled", "survey cancelled"), "cancelled")
        end
        if result.status ~= "succeeded" then
            return attempt_failed(act, result.error or error_result("survey_failed", "survey failed"))
        end
        act.survey = nil
        resolve_and_search(act, result.terrain)
    end

    -- Recheck a snapshot destination through its attachment provider. Every
    -- destination candidate comes from an installed provider, so both modes
    -- need `attachments[kind].resolve`; the result must carry a callable
    -- `recheck` (run again after the durability wait) and, for a final
    -- attachment, a callable `verify` too. All of this is checked before any
    -- survey, so an unusable attachment falls back with zero writes.
    local function resolve_destination(act, a)
        local d = a.descriptor
        local att = ops.attachments and ops.attachments[d.kind] or nil
        if type(att) ~= "table" or type(att.resolve) ~= "function" then
            return nil, error_result("attachment_unavailable", "no " .. (a.mode == "final" and "final-attachment" or "revision-checking")
                .. " provider supports " .. d.kind .. " destinations; this version cannot " .. (a.mode == "final" and "attach to "
                or "steer toward ") .. tostring(d.approach_id))
        end
        local called, resolved, why = pcall(att.resolve, att, copy(d), {mode = a.mode, endpoint = copy(act.patch.endpoint),
            preferred = copy(act.road.preferred), road_id = act.road_id})
        if not called then
            return nil, error_result("attachment_failed", "the attachment provider raised an error: " .. tostring(resolved))
        end
        if type(resolved) ~= "table" then
            return nil, error_result(type(why) == "table" and why.code or "attachment_rejected",
                type(why) == "table" and why.reason or "the destination attachment was rejected")
        end
        if type(resolved.recheck) ~= "function" or (a.mode == "final" and type(resolved.verify) ~= "function") then
            return nil, error_result("attachment_invalid", "the " .. a.mode .. " attachment for " .. tostring(d.approach_id)
                .. " lacks a callable " .. (type(resolved.recheck) ~= "function" and "recheck" or "verify"))
        end
        if resolved.revision ~= d.revision then
            return nil, error_result("stale_destination", "destination " .. tostring(d.approach_id) .. " changed from revision "
                .. tostring(d.revision) .. " to " .. tostring(resolved.revision))
        end
        if a.mode == "final" then
            local g = resolved.goal
            if type(g) ~= "table" or not integer(g.x) or not integer(g.z) then
                return nil, error_result("attachment_rejected", "the attachment has no valid goal")
            end
            a.target = {x = g.x, z = g.z}
            local claims, claims_err = claim_list(resolved.claims, #act.claims)
            if not claims then return nil, claims_err end
            for _, claim in ipairs(claims) do act.claims[#act.claims + 1] = claim end
        end
        if resolved.approaches ~= nil then
            local list = {}
            if type(resolved.approaches) ~= "table" or #resolved.approaches > MAX_APPROACHES then
                return nil, error_result("attachment_invalid", "the attachment names too many approaches")
            end
            for _, a2 in ipairs(resolved.approaches) do
                if type(a2) ~= "table" or type(a2.settlement_id) ~= "string" or type(a2.exit_id) ~= "string" then
                    return nil, error_result("attachment_invalid", "the attachment names an invalid approach")
                end
                list[#list + 1] = {settlement_id = a2.settlement_id, exit_id = a2.exit_id}
            end
            resolved.approaches = list
        end
        act.attachment = resolved
        return true
    end

    -- Expansion allowance of the attempt about to run. Destination attempts
    -- never touch the reserved fallback share; fallback attempts split what
    -- remains (including unused destination allowance), the last taking all.
    local function allowance_for(act, a)
        local remaining = MAX_EXPANSIONS - act.agg.expansions
        if a.kind == "destination" then
            return math.min(DEST_EXPANSIONS, remaining - RESERVED_EXPANSIONS)
        end
        local left = 0
        for i = act.index, #act.list do if act.list[i].kind == "fallback" then left = left + 1 end end
        return math.floor(math.max(0, math.min(remaining - DOCK_EXPANSIONS - BRIDGE_EXPANSIONS - SHORT_EXPANSIONS - TRACK_EXPANSIONS,
            LAND_FALLBACK_EXPANSIONS - act.land_expansions)) / math.max(1, left))
    end

    next_attempt = function(act)
        act.index = act.index + 1
        act.attempt_chunks, act.attempt_expansions = 0, 0
        act.attachment, act.joined, act.goals = nil, nil, nil
        act.claims = copy(act.base_claims)
        local a = act.list[act.index]
        act.attempt = a
        if not a then return next_bridge(act) end
        local allowance = allowance_for(act, a)
        if allowance < 1 then
            local err = error_result("expansion_budget", "the cycle used its shared budget of " .. MAX_EXPANSIONS
                .. " search expansions", {limit = MAX_EXPANSIONS, observed = act.agg.expansions})
            if a.kind == "destination" then return attempt_failed(act, err) end
            return next_bridge(act)
        end
        act.allowance = allowance
        if a.kind == "destination" then
            local ok, rerr = resolve_destination(act, a)
            if not ok then return attempt_failed(act, rerr) end
        end
        local start = act.patch.endpoint
        local first = {x = start.x, y = start.y, z = start.z}
        local second = {x = a.target.x, y = start.y, z = a.target.z}
        local plan, why = ops.survey.plan(first, second, act.config.world)
        if not plan then return attempt_failed(act, why or error_result("survey_failed", "survey preflight failed")) end
        local cap = a.kind == "destination" and DEST_CHUNKS or MAX_CHUNKS
        local fresh, union = {}, act.agg.chunks
        for _, c in ipairs(plan.chunks) do
            local id = c.ix .. ":" .. c.iy .. ":" .. c.iz
            if not act.chunks[id] then fresh[#fresh + 1] = id; union = union + 1 end
        end
        if union > cap then
            local err = error_result("survey_budget", "this target would raise the cycle to " .. union
                .. " distinct mapchunks (" .. (a.kind == "destination" and ("destination limit " .. DEST_CHUNKS
                    .. "; the rest is reserved for fallback") or ("limit " .. MAX_CHUNKS)) .. ")", {limit = cap, observed = union})
            if a.kind ~= "destination" then record_attempt(act, err.code, err); return finish_zero(act, err) end
            return attempt_failed(act, err)
        end
        -- Complete obstacle coverage before anything is surveyed or generated.
        local b = plan.chunk_bounds or plan.requested_bounds
        local rect = b and {x1 = b.min_x, z1 = b.min_z, x2 = b.max_x, z2 = b.max_z}
        local ids, cerr = store:collect(rect)
        if not ids then return finish_zero(act, cerr) end
        local mask, merr = obstacle_mask(ids, rect, seam_columns(act.patch))
        if not mask then return finish_zero(act, merr) end
        act.mask = mask
        for _, id in ipairs(fresh) do act.chunks[id] = true end
        act.agg.chunks = union
        act.agg.chunk_requests = act.agg.chunk_requests + plan.chunk_count
        act.attempt_chunks = #fresh
        set_stage(act, "surveying")
        local ok, service, err = pcall(ops.start_survey, first, second, OWNER, act.config.world)
        if not ok then err = error_result("survey_failed", "survey startup failed: " .. tostring(service)); service = nil end
        if not service then return attempt_failed(act, err or error_result("survey_failed", "terrain survey could not start")) end
        act.survey = service
        later(act, function() poll_survey(act) end, 0.1)
    end

    -- Access wrapper for discovery: each 16x16 column tile of the completed
    -- fallback survey is loaded from existing mapblocks the first time it is read
    -- in a slice; a failed load marks the slice failed and reads as unknown.
    local function loading_access(act)
        local b = act.dock_terrain.bounds
        local wrapped = {}
        for k, v in pairs(access) do wrapped[k] = v end
        wrapped.get_node = function(p)
            local x, z = math.floor(p.x / 16) * 16, math.floor(p.z / 16) * 16
            local key = x .. ':' .. z
            if not act.dock_loaded[key] then
                local loaded, result = pcall(ops.load_area, {x=x,y=b.min_y,z=z}, {x=x+15,y=b.max_y,z=z+15})
                if not loaded or result == false then act.dock_load_failed = true; return nil end
                act.dock_loaded[key] = true
            end
            return access.get_node(p)
        end
        return wrapped
    end

    -- Bridge fallback, tried after every ordinary attempt and before docks. It
    -- reuses the completed fallback survey and obstacle mask, discovers sites in
    -- bounded slices, and tries at most BRIDGE_EXPANSIONS of planner search. A
    -- failed or exhausted bridge phase continues with the dock.
    next_bridge = function(act)
        if not act.bridge then
            -- Every ordinary attempt failed. When a possible town site masked part
            -- of the surveyed land, that may be why: neither a bridge nor a terminal
            -- dock is built around it. Wait for the site to clear instead.
            if act.holds and #act.holds > 0 then
                return finish_waiting(act, act.last_error or error_result("bounded_no_route", "no directional target produced a road"),
                    "towns", act.holds)
            end
            act.bridge = {ran = false, routes = {}, used_expansions = 0, remaining_expansions = BRIDGE_EXPANSIONS}
            if not ops.bridge_candidates or not ops.bridge_geometry or not act.dock_terrain
                or act.agg.expansions >= MAX_EXPANSIONS then
                act.bridge.reason = not act.dock_terrain and "no completed fallback survey"
                    or "bridge discovery unavailable or cycle exhausted"
                return next_short(act)
            end
            local ok, why = check_seam(act.patch, act.start_owner)
            if not ok then return finish_zero(act, why) end
            act.bridge.ran = true
            local wrapped = loading_access(act)
            local made, job, err = pcall(ops.bridge_candidates.new, act.dock_terrain, act.patch.endpoint,
                act.road.preferred, wrapped, ops.classify, ops.has_timer, {}, act.patch, ops.bridge_geometry)
            if not made or not job then
                act.bridge.reason = "bridge discovery could not start"
                return next_short(act)
            end
            act.bridge_job = job
            set_stage(act, "bridge_discovery")
            local function slice()
                act.dock_loaded = {}
                local called, result = pcall(job.step, job, 1000)
                if not called or act.dock_load_failed then
                    return finish_zero(act, error_result("inspection_failed", "bridge inspection could not load or read terrain"))
                end
                act.bridge.sites = result.metrics.sites
                act.bridge.observations = result.metrics.observations
                if result.status == "running" then return later(act, slice, 0) end
                act.bridge_job = nil
                if result.status ~= "succeeded" then
                    act.bridge.reason = "bridge discovery failed: " .. tostring(result.error and result.error.code)
                    return next_short(act)
                end
                act.bridge_candidates = result.candidates
                act.bridge.qualified = #result.candidates
                act.bridge.rejected = result.metrics.sites - #result.candidates
                act.bridge.rejections = result.metrics.rejections
                act.bridge_index = 0
                return later(act, function() next_bridge(act) end, 0)
            end
            return later(act, slice, 0)
        end
        act.bridge_index = act.bridge_index + 1
        local candidate = act.bridge_candidates and act.bridge_candidates[act.bridge_index]
        if not candidate then return next_short(act) end
        local remaining = math.min(BRIDGE_PER_CANDIDATE, BRIDGE_EXPANSIONS - act.bridge.used_expansions,
            MAX_EXPANSIONS - act.agg.expansions)
        if remaining < 1 then return next_short(act) end
        local good, why = check_seam(act.patch, act.start_owner)
        if not good then return finish_zero(act, why) end
        act.attempt = {kind = "bridge", candidate = candidate}
        act.attempt_chunks, act.attempt_expansions, act.goals = 0, 0, nil
        act.attachment, act.joined, act.claims = nil, nil, copy(act.base_claims)
        act.terrain, act.mask = act.dock_terrain, act.dock_mask
        local start, goal = act.patch.endpoint, candidate.landing
        local startp = {origin = "growth_seam", requested = {x = start.x, y = start.y + 0.5, z = start.z},
            ground = copy(start), resolved = copy(start)}
        if candidate.kind == "direct" then
            local request = {start = copy(start), goal = copy(goal), start_heading = act.patch.heading,
                start_seam = copy(act.patch), bridge = candidate, provenance = {start = startp,
                    goal = {requested = {x = start.x, y = start.y + 0.5, z = start.z}, ground = copy(start), resolved = copy(start)}}}
            return compose_route(act, {request = request, centerline = {copy(start)}, headings = {}, cost = 0, metrics = {},
                parameters = {weights = copy(act.config.planner.weights), road_material = act.config.planner.road_material}})
        end
        -- The planner's arrival height at the landing must be the deck height.
        local col = act.terrain.get_column(goal.x, goal.z)
        if type(col) ~= "table" or col.status ~= "ok" or col.ground_y ~= goal.y then
            return attempt_failed(act, error_result("invalid_endpoint", "bridge landing is not at deck height", {position = copy(goal)}))
        end
        local request = {start = copy(start), goal = copy(goal), start_heading = act.patch.heading, start_seam = copy(act.patch),
            bridge = candidate, goal_attachment = {version = 1, kind = "bridge", headings = {candidate.heading}},
            provenance = {start = startp, goal = {requested = {x = goal.x, y = goal.y + 0.5, z = goal.z},
                ground = copy(goal), resolved = copy(goal)}}}
        local config = {weights = act.config.planner.weights, road_material = act.config.planner.road_material,
            max_expansions = remaining, seam_access = access, seam_has_timer = ops.has_timer}
        local made, search, err = pcall(ops.new_planner, act.terrain, request, config)
        if not made then return finish_zero(act, error_result("invalid_config", "bridge planner failed: " .. tostring(search))) end
        if not search then return attempt_failed(act, err or error_result("invalid_config", "bridge planner could not start")) end
        act.search, act.search_expansions = search, 0
        set_stage(act, "bridge_search")
        return search_slice(act)
    end

    -- Short land targets (#166), tried after the long targets and any bridge and
    -- before a terminal dock. They reuse the first completed fallback survey and
    -- obstacle mask like bridges and docks, so they add no chunks. They have their
    -- own expansion share; the dock's share is never spent here. Targets that
    -- cannot run are listed in the attempt record as skipped.
    local function skip_short(act, from, reason)
        for i = from, #act.short.list do
            local f = act.short.list[i]
            act.log[#act.log + 1] = {kind = "short", length = f.length, outcome = "skipped", reason = reason,
                chunks_new = 0, expansions = 0}
        end
        act.short.reason = reason
    end

    next_short = function(act)
        if not act.short then
            local list = policy.short(act.patch.endpoint, act.road.preferred)
            act.short = {list = list, index = 0, used_expansions = 0, remaining_expansions = SHORT_EXPANSIONS}
        end
        local short = act.short
        short.remaining_expansions = SHORT_EXPANSIONS - short.used_expansions
        short.index = short.index + 1
        local f = short.list[short.index]
        if not f then return next_track(act) end
        if not act.dock_terrain then
            skip_short(act, short.index, "no completed fallback survey")
            return next_track(act)
        end
        local budget = math.min(short.remaining_expansions, MAX_EXPANSIONS - act.agg.expansions - DOCK_EXPANSIONS - TRACK_EXPANSIONS)
        local allowance = math.floor(math.max(0, budget) / (#short.list - short.index + 1))
        if allowance < 1 then
            skip_short(act, short.index, "short target allowance exhausted or reserved for the track and dock")
            return next_track(act)
        end
        local ok, why = check_seam(act.patch, act.start_owner)
        if not ok then return finish_zero(act, why) end
        act.attempt = {kind = "short", length = f.length, target = copy(f.target)}
        act.attempt_chunks, act.attempt_expansions = 0, 0
        act.attachment, act.joined, act.claims = nil, nil, copy(act.base_claims)
        act.terrain, act.mask = act.dock_terrain, act.dock_mask
        act.allowance = allowance
        short.ran = true
        act.goals = directional_goals(act, act.terrain)
        act.goal_index, act.goal_error, act.endpoint_error, act.water_error = 0, nil, nil, nil
        set_stage(act, "resolving")
        return next_goal(act)
    end

    -- One track search (#177): when every land target, bridge and short target has failed,
    -- a one-node-wide path may still get through steep ground to a place where an ordinary
    -- road resumes. It reuses the first completed fallback survey and obstacle mask, has
    -- its own expansion share and, on success, goes through composition like any approach.
    next_track = function(act)
        act.track = {ran = false, used_expansions = 0, remaining_expansions = TRACK_EXPANSIONS}
        local budget = math.min(TRACK_EXPANSIONS, MAX_EXPANSIONS - act.agg.expansions - DOCK_EXPANSIONS)
        if not ops.track or not act.dock_terrain or budget < 1 then
            act.track.reason = not ops.track and "tracks unavailable" or not act.dock_terrain and "no completed fallback survey"
                or "track allowance reserved for the dock"
            return next_dock(act)
        end
        local ok, why = check_seam(act.patch, act.start_owner)
        if not ok then return finish_zero(act, why) end
        act.attempt = {kind = "track"}
        act.attempt_chunks, act.attempt_expansions, act.goals = 0, 0, nil
        act.attachment, act.joined, act.claims = nil, nil, copy(act.base_claims)
        act.terrain, act.mask = act.dock_terrain, act.dock_mask
        act.track.ran = true
        -- A footbridge reads single nodes beyond the survey's band, inside its bounds, like discovery does.
        act.dock_access = act.dock_access or loading_access(act)
        local wrapped, bounds = act.dock_access, act.dock_terrain.bounds
        local function deck_read(x, y, z)
            if x < bounds.min_x or x > bounds.max_x or y < bounds.min_y or y > bounds.max_y
                or z < bounds.min_z or z > bounds.max_z then return nil end
            local p = {x = x, y = y, z = z}
            local n_ok, node = pcall(wrapped.get_node, p)
            if not n_ok or type(node) ~= "table" or type(node.name) ~= "string" then return nil end
            local meta = false
            if node.name ~= "air" then
                local m_ok, m = pcall(wrapped.has_metadata, p)
                if not m_ok then return nil end
                meta = m
            end
            local p_ok, protected = pcall(wrapped.is_protected, p, act.dock_terrain.owner or OWNER)
            local c_ok, c = pcall(ops.classify, node, meta)
            if not (p_ok and type(protected) == "boolean" and c_ok and type(c) == "table" and c.kind ~= "unknown") then return nil end
            return {kind = c.kind, material = c.material, node_param2 = c.node_param2, protected = protected}
        end
        local made, search, err = pcall(ops.track.new, act.terrain, act.patch, act.road.preferred,
            {weights = act.config.planner.weights, road_material = act.config.planner.road_material, max_expansions = budget,
                deck_read = deck_read})
        if not made then return attempt_failed(act, error_result("invalid_config", "track search failed to start: " .. tostring(search))) end
        if not search then return attempt_failed(act, err or error_result("invalid_config", "track search could not start")) end
        act.search, act.search_expansions = search, 0
        set_stage(act, "track_search")
        return search_slice(act)
    end

    -- Reuse the first completed directional survey. Discovery loads existing
    -- mapblocks in small tiles, never emerges additional terrain. Its access
    -- wrapper is stable for the lifetime of the discovery cycle.
    -- Add one discovery job's metrics to the totals shown for the whole dock phase.
    local function dock_totals(act, m, candidates)
        local d, p = act.dock, act.dock_prior
        for _, k in ipairs({"sites", "observations", "considered", "boat_rejected", "deferred"}) do d[k] = (p[k] or 0) + (m[k] or 0) end
        d.truncated = d.truncated or m.truncated == true
        d.reasons = copy(p.reasons)
        for k, v in pairs(m.reasons or {}) do d.reasons[k] = (d.reasons[k] or 0) + v end
        if candidates then
            d.qualified = (p.qualified or 0) + #candidates
            d.rejected = (p.rejected or 0) + m.sites - #candidates
        end
    end

    -- One discovery job from act.patch's endpoint facing act.dock_outward, sharing the cycle's observation limit.
    local function dock_discovery(act)
        -- The access wrapper stays the same for the whole cycle.
        act.dock_access = act.dock_access or loading_access(act)
        local wrapped = act.dock_access
        act.dock_cycle = act.dock_cycle or ops.dock_candidates.new_cycle()
        local made, job, err = pcall(ops.dock_candidates.new, act.dock_terrain, act.patch.endpoint,
            act.dock_outward or act.road.preferred, wrapped, ops.classify, ops.has_timer, act.dock_cycle, act.patch)
        if not made or not job then return finish_zero(act, err or error_result("invalid_config", "dock discovery could not start")) end
        act.dock_job = job
        set_stage(act, "dock_discovery")
        local function slice()
            act.dock_loaded = {}
            local called, result = pcall(job.step, job, 1000)
            if not called or act.dock_load_failed then
                return finish_zero(act, error_result("inspection_failed", "dock inspection could not load or read terrain"))
            end
            dock_totals(act, result.metrics)
            if result.status == "running" then return later(act, slice, 0) end
            act.dock_job = nil
            if result.status ~= "succeeded" then
                local err = result.error or error_result("inspection_failed", "dock discovery failed")
                if err.code ~= "observation_budget" then return finish_zero(act, err) end
                -- The land routes already failed; keep their error as the stop reason and record the budget here.
                act.dock.code, act.dock.reason = err.code, err.reason
                return all_failed(act)
            end
            dock_totals(act, result.metrics, result.candidates)
            act.dock_candidates = result.candidates
            act.dock_index = 0
            return later(act, function() next_dock(act) end, 0)
        end
        return later(act, slice, 0)
    end

    -- The seam of the built road at a lattice point of a record's centerline, read from the live world.
    local function restart_seam(record, index)
        local c = record.centerline
        local tail = {c[index - 2], c[index - 1], c[index]}
        local minp, maxp = list_bounds(tail)
        minp = {x = minp.x - 3, y = minp.y - 2, z = minp.z - 3}
        maxp = {x = maxp.x + 3, y = maxp.y + 4, z = maxp.z + 3}
        local loaded, result = pcall(ops.load_area, minp, maxp)
        if not loaded or result == false then return nil end
        local patch = seam.capture(raster, tail, function(p) return access.get_node(p) end, ops.classify)
        if patch and check_seam(patch, record.owner) then return patch end
    end

    -- When the normal dock sites fail, a road that already reaches the shore may still finish with a
    -- dock (#181): repeat the discovery from a seam recaptured further back on the last segment (and
    -- also facing sideways), so the sites lie beside or behind the road end. The old end stays as a
    -- spur; all of it may be recut. Restarts share the dock phase's limits and its first survey.
    local function next_restart(act)
        local d, last = act.dock, act.last
        local base = act.dock_base
        if not base then
            base = {patch = act.patch, terrain = act.dock_terrain, mask = act.dock_mask}
            act.dock_base = base
            d.restarts = {tried = 0}
        end
        -- Only a road with water where the sites would stand (the "landing" reason) can gain from backing up.
        local wet = d.reasons and d.reasons.landing and d.reasons.landing > 0
        local c = wet and ops.dock_restarts ~= false and last and not (last.bridge or last.track or last.dock) and last.centerline
        while c and act.dock_restart < #DOCK_RESTARTS do
            act.dock_restart = act.dock_restart + 1
            local spec = DOCK_RESTARTS[act.dock_restart]
            local index = #c - spec.back
            if index >= 3 and act.agg.expansions < MAX_EXPANSIONS and d.remaining_expansions > 0 then
                local patch = restart_seam(last, index)
                local allowed
                if patch then
                    allowed = seam_columns(patch)
                    for i = index, #c - 1 do
                        local edge = raster.segment(c[i], c[i + 1])
                        for _, p in ipairs(edge and edge.columns or {}) do allowed[key2(p)] = true end
                    end
                end
                local b = act.dock_unmasked and act.dock_unmasked.bounds
                local ids = allowed and store:collect({x1 = b.min_x, z1 = b.min_z, x2 = b.max_x, z2 = b.max_z})
                local mask = ids and obstacle_mask(ids, {x1 = b.min_x, z1 = b.min_z, x2 = b.max_x, z2 = b.max_z}, allowed)
                if mask then
                    local pref = act.road.preferred
                    act.patch, act.allowed = patch, allowed
                    act.dock_mask, act.dock_terrain = mask, mask_terrain(act.dock_unmasked, mask)
                    act.dock_outward = {x = pref.x * (1 - math.abs(spec.side)) - pref.z * spec.side,
                        z = pref.z * (1 - math.abs(spec.side)) + pref.x * spec.side}
                    d.restart = {back = 4 * spec.back, side = spec.side}
                    d.restarts.tried = d.restarts.tried + 1
                    act.dock_prior = {reasons = copy(d.reasons or {})}
                    for _, k in ipairs({"sites", "observations", "considered", "boat_rejected", "deferred", "qualified", "rejected"}) do
                        act.dock_prior[k] = d[k]
                    end
                    return dock_discovery(act)
                end
            end
        end
        act.patch, act.allowed, act.dock_terrain, act.dock_mask, act.dock_outward = base.patch, nil, base.terrain, base.mask, nil
        d.restart = nil
        return all_failed(act)
    end

    -- Reuse the first completed directional survey. Discovery loads existing
    -- mapblocks in small tiles, never emerges additional terrain. Its access
    -- wrapper is stable for the lifetime of the discovery cycle.
    next_dock = function(act)
        if not act.dock then
            act.dock = {ran = false, routes = {}, used_expansions = 0, remaining_expansions = DOCK_EXPANSIONS}
            if not ops.dock_candidates or not act.dock_terrain or act.agg.expansions >= MAX_EXPANSIONS then
                act.dock.reason = not act.dock_terrain and "no completed fallback survey" or "dock discovery unavailable or cycle exhausted"
                return all_failed(act)
            end
            local ok, why = check_seam(act.patch, act.start_owner)
            if not ok then return finish_zero(act, why) end
            act.dock.ran = true
            act.dock_restart, act.dock_prior = 0, {reasons = {}}
            return dock_discovery(act)
        end
        act.dock_index = act.dock_index + 1
        local candidate = act.dock_candidates and act.dock_candidates[act.dock_index]
        if not candidate then return next_restart(act) end
        local remaining = math.min(DOCK_PER_CANDIDATE, DOCK_EXPANSIONS - act.dock.used_expansions,
            MAX_EXPANSIONS - act.agg.expansions)
        if remaining < 1 then
            return finish_zero(act, error_result("expansion_budget", "dock search allowance exhausted", {limit=DOCK_EXPANSIONS, observed=act.dock.used_expansions}))
        end
        local good, why = check_seam(act.patch, act.start_owner)
        if not good then return finish_zero(act, why) end
        act.attempt = {kind="dock", candidate=candidate}
        act.attempt_chunks, act.attempt_expansions, act.goals = 0, 0, nil
        act.attachment, act.joined, act.claims = nil, nil, copy(act.base_claims)
        act.terrain, act.mask = act.dock_terrain, act.dock_mask
        local start, goal = act.patch.endpoint, candidate.landing
        if candidate.version == 2 then
            local request = {start=copy(start), goal=copy(goal), start_heading=act.patch.heading, start_seam=copy(act.patch),
                terminal_dock=candidate, provenance={
                    start={origin="growth_seam",requested={x=start.x,y=start.y+0.5,z=start.z},ground=copy(start),resolved=copy(start)},
                    goal={requested={x=start.x,y=start.y+0.5,z=start.z},ground=copy(start),resolved=copy(goal)}}}
            return compose_route(act, {request=request,centerline={copy(start)},headings={},cost=0,metrics={},
                parameters={weights=copy(act.config.planner.weights),road_material=act.config.planner.road_material}})
        end
        local col = act.terrain.get_column(goal.x, goal.z)
        if not col or col.status ~= "ok" or not integer(col.ground_y) then
            return attempt_failed(act, error_result("invalid_endpoint", "dock landing is unavailable", {position=copy(goal)}))
        end
        local ground = {x=goal.x,y=col.ground_y,z=goal.z}
        local request = {start=copy(start), goal=copy(goal), start_heading=act.patch.heading, start_seam=copy(act.patch),
            terminal_dock=candidate, provenance={
                start={origin="growth_seam",requested={x=start.x,y=start.y+0.5,z=start.z},ground=copy(start),resolved=copy(start)},
                goal={requested={x=goal.x,y=ground.y+0.5,z=goal.z},ground=ground,resolved=copy(goal)}}}
        local config = {weights=act.config.planner.weights, road_material=act.config.planner.road_material,
            max_expansions=remaining, seam_access=access, seam_has_timer=ops.has_timer}
        local made, search, err = pcall(ops.new_planner, act.terrain, request, config)
        if not made then return finish_zero(act, error_result("invalid_config", "dock planner failed: " .. tostring(search))) end
        if not search then return attempt_failed(act, err or error_result("invalid_config", "dock planner could not start")) end
        act.search, act.search_expansions = search, 0
        set_stage(act, "dock_search")
        return search_slice(act)
    end

    -- Snapshot of the known destinations, taken before any survey. A provider
    -- that is installed but unhealthy fails the cycle closed.
    local function unavailable(d)
        local claim, cerr = hooks.claim(d.id, d.approach_id)
        if cerr then return "claim_lookup_failed" end
        if claim then return "claimed" end
        if ops.destination_unavailable then
            local ok, why = pcall(ops.destination_unavailable, copy(d))
            if not ok then return "unavailable" end
            if why ~= nil and why ~= false then return type(why) == "string" and why or "unavailable" end
        end
        return nil
    end
    local function select_destinations(road_id, road)
        local selection, serr = policy.select({road = {road_id = road_id, endpoint = copy(road.endpoint),
            preferred = copy(road.preferred), source = copy(road.source)}, providers = ops.providers or {},
            unavailable = unavailable})
        if not selection then return nil, serr end
        local list, candidates = {}, {}
        for _, c in ipairs(selection.candidates) do
            local d = c.descriptor
            list[#list + 1] = {kind = "destination", mode = c.mode, descriptor = copy(d), approach_id = d.approach_id,
                target = copy(c.target), length = math.floor(c.distance + 0.5)}
            candidates[#candidates + 1] = {kind = d.kind, id = d.id, approach_id = d.approach_id, mode = c.mode,
                distance = math.floor(c.distance + 0.5), result = c.outcome}
        end
        for _, f in ipairs(selection.fallback) do
            list[#list + 1] = {kind = "fallback", length = f.length, target = copy(f.target)}
        end
        local rejected = {}
        for i = 1, math.min(#selection.rejected, MAX_REJECTED) do rejected[i] = copy(selection.rejected[i]) end
        return list, selection.scan, candidates, rejected, #selection.rejected
    end

    local EXTENDABLE = {
        planning = "a growth cycle is already planning this road",
        building = "a segment is being built; wait for it or cancel",
        uncertain = "an earlier segment may have been written; it needs a separately reviewed recovery decision",
        retired = "this road was retired",
        connected = "this road is connected and does not grow",
        terminal = "this road has reached a terminal port and does not grow",
        stopped = "this road is stopped; use retry after reviewing the reason",
    }

    local function extend_unchecked(road_id, actor, options)
        local ok, why = disabled(); if not ok then return nil, why end
        local road = store:road(road_id)
        if not road then return nil, error_result("unknown_road", "no growth road " .. tostring(road_id)) end
        if road.state ~= "open" then
            return nil, error_result("not_extendable", EXTENDABLE[road.state] or "the road is not open", {state = road.state})
        end
        -- An end-to-end join reserves this very endpoint (also when interrupted).
        local joined = store:claim("endjoin:" .. road_id)
        if joined then
            return nil, error_result("not_extendable", "an end-to-end road join by " .. tostring(joined.road_id)
                .. " claims this endpoint (" .. tostring(joined.state) .. ")", {state = road.state, claim = "endjoin:" .. road_id})
        end
        local claims = {}
        for _, claim in ipairs(options and options.claims or {}) do
            if #claims >= MAX_CLAIMS_PER_CYCLE or type(claim) ~= "table" or type(claim.id) ~= "string" or claim.id == ""
                or #claim.id > 256 or type(claim.kind) ~= "string" then
                return nil, error_result("invalid_request", "claims must be at most " .. MAX_CLAIMS_PER_CYCLE .. " tables with id and kind")
            end
            claims[#claims + 1] = {id = claim.id, kind = claim.kind, side = claim.side}
        end
        local last, lerr = store:load_record(road.last_segment_id)
        if not last then return nil, lerr end
        local patch = last.next_seam
        if type(patch) ~= "table" or not point(patch.endpoint) or patch.endpoint.x ~= road.endpoint.x
            or patch.endpoint.y ~= road.endpoint.y or patch.endpoint.z ~= road.endpoint.z
            or patch.heading ~= road.local_heading or not cardinal(road.preferred) then
            return nil, error_result("seam_changed", "the stored seam does not match the road endpoint")
        end
        -- Read-only: an edited seam is reported without consuming anything.
        local good, serr = check_seam(patch, last.owner)
        if not good then return nil, serr end
        local config, cerr = ops.world_config()
        if not config then return nil, cerr or error_result("unsupported_world", "world configuration is unavailable") end
        local act = {token = 0, index = 0, stage = "planning", stage_at = ops.now(), timings = {}, chunks = {}, outcomes = {}, log = {}, claims = copy(claims),
            base_claims = claims,
            agg = {chunks = 0, chunk_requests = 0, expansions = 0}, land_expansions = 0, road_id = road_id, road = road, patch = patch,
            start_owner = last.owner, last = last, config = config, actor = actor, from_revision = road.revision,
            origin_op_id = road.origin_op_id}
        local slot, busy = jobs:hold({kind = "growth",
            cancel = function(who) return self:cancel(road_id, who) end,
            status = function() return {road_id = road_id, stage = act.stage, segment_id = act.segment_id} end})
        if not slot then return nil, busy end
        act.slot = slot
        -- Snapshot destinations before anything is surveyed; discoveries made
        -- later are considered next cycle.
        local list, scan, candidates, rejected, rejected_total = select_destinations(road_id, road)
        if not list then jobs:release(slot); return nil, scan end
        act.list, act.scan, act.candidates, act.rejected = list, scan, candidates, rejected
        act.scan.rejected_total = rejected_total
        -- Intent: allocate the identity and consume the activation before any survey.
        local sequence
        local intended, ierr = store:update(function(d)
            local r = d.roads[road_id]
            if not r or r.state ~= "open" or r.revision ~= act.from_revision then
                return nil, error_result("stale_revision", "the road changed before its cycle began")
            end
            sequence = r.next_seq
            r.next_seq = sequence + 1
            local sid = road_id .. ":s" .. sequence .. ":r" .. r.revision
            r.state = "planning"; r.activation = "consumed"; r.stop = nil
            r.pending = {segment_id = sid, from_revision = r.revision, sequence = sequence, writes = "none", state = "planning"}
            return true
        end)
        if not intended then jobs:release(slot); return nil, ierr end
        act.sequence = sequence
        act.segment_id = road_id .. ":s" .. sequence .. ":r" .. act.from_revision
        self.active = act
        notify(road_id)
        later(act, function() next_attempt(act) end, 0)
        if self.active ~= act then
            local after = store:road(road_id)
            return nil, after and after.stop or error_result("survey_failed", "the cycle could not be scheduled")
        end
        return act.segment_id
    end

    -- A refusal other than a busy slot ends the wait: automatic growth then follows the
    -- ordinary leave-and-return rule and the refusal is reported once, instead of the
    -- same refused retry repeating for a player standing nearby.
    function self:extend(road_id, actor, options)
        local id, err = extend_unchecked(road_id, actor, options)
        if not id and type(err) == "table" and err.code ~= "busy" and waits[road_id] then
            waits[road_id] = nil; wait_count = wait_count - 1
        end
        return id, err
    end

    ------------------------------------------------------------ cancel/retry/retire
    function self:cancel(road_id, actor)
        local act = self.active
        if not act or (road_id ~= nil and act.road_id ~= road_id) then
            return nil, error_result("no_plan", "there is no active growth cycle" .. (road_id and (" for " .. tostring(road_id)) or ""))
        end
        act.cancelled_by = actor
        if act.builder_entered then
            -- The builder may already have written: stop callbacks, keep the reservation.
            finish_uncertain(act, error_result("cancelled", "cancelled after construction started" .. (actor and (" by " .. tostring(actor)) or "")
                .. "; writes are unknown"), "unknown")
        else
            finish_zero(act, error_result("cancelled", "growth cycle cancelled" .. (actor and (" by " .. tostring(actor)) or "")), "cancelled")
        end
        return true
    end

    function self:retry(road_id, actor)
        local ok, why = disabled(); if not ok then return nil, why end
        local road = store:road(road_id)
        if not road then return nil, error_result("unknown_road", "no growth road " .. tostring(road_id)) end
        if road.state ~= "stopped" then
            return nil, error_result("not_retryable", "only a stopped road with known zero writes can be retried (state "
                .. road.state .. ")", {state = road.state})
        end
        if self.active then return nil, error_result("busy", "another road job owns the server slot") end
        local last, lerr = store:load_record(road.last_segment_id)
        if not last then return nil, lerr end
        local good, serr = check_seam(last.next_seam, last.owner)
        if not good then return nil, serr end
        local reopened, rerr = store:update(function(d)
            local r = d.roads[road_id]
            if not r or r.state ~= "stopped" or r.pending then return nil, error_result("not_retryable", "the road changed") end
            r.state = "open"; r.stop_history = copy(r.stop); r.stop = nil
            return true
        end)
        if not reopened then return nil, rerr end
        local id, err = self:extend(road_id, actor)
        if not id then
            store:settle(function(d)
                local r = d.roads[road_id]
                if r and r.state == "open" then r.state = "stopped"; r.stop = r.stop_history end
            end)
            return nil, err
        end
        return id
    end

    function self:retire(road_id, actor)
        local ok, why = disabled(); if not ok then return nil, why end
        local road = store:road(road_id)
        if not road then return nil, error_result("unknown_road", "no growth road " .. tostring(road_id)) end
        if road.state == "retired" then return true end
        if road.state == "planning" or road.state == "building" then
            return nil, error_result("busy", "cancel the active cycle before retiring the road", {state = road.state})
        end
        local updated, uerr = store:update(function(d)
            local r = d.roads[road_id]
            if not r or r.state == "planning" or r.state == "building" then return nil, error_result("busy", "the road is active") end
            r.retired = {was = r.state, by = actor, at = store:now()}
            r.state = "retired"
            return true
        end)
        if not updated then return nil, uerr end
        return true
    end

    ------------------------------------------------------------ inspect
    -- Compare intended seam nodes with the loaded world. Read-only: existing
    -- mapblocks may be loaded, nothing is generated, promoted or repaired.
    local function compare_list(list, seam_index)
        local minp, maxp = list_bounds(list)
        local loaded, result = pcall(ops.load_area, minp, maxp)
        local report = {checked = #list, mismatched = 0, samples = {}, loaded = loaded and result ~= false}
        for _, p in ipairs(list) do
            local reason
            local g_ok, node = pcall(access.get_node, p)
            if not g_ok or type(node) ~= "table" or not seam.matches_node(p, node, seam_index) then
                reason = "node differs or is unloaded"
            else
                local m_ok, meta = pcall(access.has_metadata, p)
                local t_ok, timer = pcall(ops.has_timer, p)
                if not m_ok or meta ~= false or not t_ok or timer ~= false then reason = "metadata or timer present or unknown" end
            end
            if reason then
                report.mismatched = report.mismatched + 1
                if #report.samples < MAX_SAMPLES then
                    report.samples[#report.samples + 1] = {x = p.x, y = p.y, z = p.z, expected = p.name, reason = reason}
                end
            end
        end
        report.matches = report.mismatched == 0
        return report
    end
    local function compare_patch(patch) return compare_list(patch.preserved, seam.preserved_index(patch.preserved)) end

    -- The existing particle renderer bounds sampling and checks every step.
    -- Return only a completed port's saved approach and its dock centerline.
    function self:preview(road_id)
        local ok, why = disabled(); if not ok then return nil, why end
        local road = store:road(road_id)
        if not road then return nil, error_result("unknown_road", "no growth road " .. tostring(road_id)) end
        if road.state ~= "terminal" then return nil, error_result("no_preview", "this road has no completed port") end
        local record, err = store:load_record(road.last_segment_id)
        if not record then return nil, err end
        local d, line = record.dock, copy(record.centerline)
        if type(d) ~= "table" or not point(d.landing) or not cardinal(d.direction)
            or not integer(d.length) or d.length < 11 or d.length > 14
            or (d.version == 1 and d.deck_y ~= d.landing.y)
            or (d.version == 2 and (d.deck_start_row ~= 2 or d.deck_y < d.landing.y or d.deck_y > d.landing.y + 1))
            or (d.version ~= 1 and d.version ~= 2)
            or type(line) ~= "table" or #line < (d.version == 2 and 1 or 2) or #line > MAX_CENTERLINE
            or not equal(line[#line], d.landing) then
            return nil, error_result("invalid_geometry", "the saved port geometry is invalid")
        end
        for row = 4, d.length - 2, 4 do
            line[#line + 1] = {x=d.landing.x + row*d.direction.x,y=d.deck_y,z=d.landing.z + row*d.direction.z}
        end
        local row = d.length - 1
        local tip = {x=d.landing.x + row*d.direction.x,y=d.deck_y,z=d.landing.z + row*d.direction.z}
        if not point(tip) or not record.completion or not equal(record.completion.location, tip) then
            return nil, error_result("invalid_geometry", "the saved port tip is invalid")
        end
        line[#line + 1] = tip
        return line
    end

    -- Read-only (#196): footprint columns of every stored segment that fall inside the
    -- inclusive rect, as {x, y, z, kind} with kind "road", "bridge", "dock" or "track".
    -- More than `limit` columns returns nil, "budget"; an unreadable store returns nil
    -- plus an error. Callers skip on either.
    function self:road_columns(rect, limit)
        local ok, why = disabled(); if not ok then return nil, why end
        if type(limit) ~= "number" then return nil, error_result("invalid_request", "a column limit is required") end
        local ids, cerr = store:collect(rect)
        if not ids then return nil, cerr end
        local out = {}
        for _, id in ipairs(ids) do
            local list, kind = stored_columns(id)
            if not list then return nil, kind end
            for _, p in ipairs(list) do
                if p.x >= rect.x1 and p.x <= rect.x2 and p.z >= rect.z1 and p.z <= rect.z2 then
                    if #out >= limit then return nil, "budget" end
                    out[#out + 1] = {x = p.x, y = p.y, z = p.z, kind = kind}
                end
            end
        end
        return out
    end

    function self:inspect(road_id, actor)
        local ok, why = disabled(); if not ok then return nil, why end
        local road = store:road(road_id)
        if not road then return nil, error_result("unknown_road", "no growth road " .. tostring(road_id)) end
        local report = summarize(road_id, road)
        report.last_bridge = last_bridge(road)
        report.claims, report.claims_total = store:claims_of(road_id, 16)
        local ids = store:entry_ids()
        for _, sid in ipairs(road.segments) do
            local e = store:entry(sid)
            report.segments_state = report.segments_state or {}
            if #report.segments_state < store.LIMITS.road_segments then
                report.segments_state[#report.segments_state + 1] = {id = sid, state = e and e.state, writes = e and e.writes}
            end
        end
        report.index_entries = #ids
        local target_id = road.pending and road.pending.segment_id or road.last_segment_id
        local record, rerr = store:load_record(target_id)
        if not record then
            report.world = {status = "unknown", reason = rerr and rerr.reason}
            return report
        end
        local patch = record.next_seam
        report.world = {segment_id = target_id, intended = road.pending and "pending segment seam" or "current endpoint seam"}
        if record.completion and record.completion.kind == "port" and type(record.verification) == "table"
            and #record.verification > 0 then
            local cmp = compare_list(record.verification)
            report.world.intended = "terminal writes and dock surfaces"
            report.world.comparison = cmp
            report.world.status = cmp.matches and "matches_intended" or "mismatch"
        elseif type(patch) == "table" and seam.validate(raster, patch) then
            local cmp = compare_patch(patch)
            report.world.comparison = cmp
            report.world.status = cmp.matches and "matches_intended" or "mismatch"
        else
            report.world.status = "intended_seam_invalid"
        end
        -- A bridge or footbridge also saved its deck and headroom nodes.
        if (type(record.bridge) == "table" or type(record.track) == "table") and type(record.verification) == "table"
            and #record.verification > 0 then
            local cmp = compare_list(record.verification)
            report.world.bridge = cmp
            if not cmp.matches then report.world.status = "mismatch" end
        end
        -- A final attachment also saved the exact exit and transition nodes it relies on.
        local attached = record.attachment
        if type(attached) == "table" and type(attached.nodes) == "table" and #attached.nodes > 0
            and #attached.nodes <= MAX_ATTACHMENT_NODES then
            local cmp = compare_list(attached.nodes)
            cmp.landing = copy(attached.landing)
            report.world.attachment = cmp
            if not cmp.matches then report.world.status = "mismatch" end
        end
        report.note = "Inspection never promotes, repairs or replays work."
        return report
    end

    return self
end

growth.OWNER = OWNER
growth.MAX_CHUNKS, growth.MAX_EXPANSIONS = MAX_CHUNKS, MAX_EXPANSIONS
return growth
