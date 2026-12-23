-- SPDX-License-Identifier: GPL-3.0-or-later
-- Disposable-world trial: biome-dependent road materials (issue #149).
-- 1. Probes core.get_biome_data along a line BEFORE the area is generated, then
--    generates it and probes again; logs how many answers changed.
-- 2. Finds biome borders on the line whose two sides map to different road
--    families, then plans, composes and builds a real road across the first
--    border with usable ground, using the real survey, planner, composer and
--    builder, and reports the material census along the road.
-- Results are ROADS_TRIAL_* log lines.
local root = core.get_modpath('country_roads')
local function load(n) return dofile(root .. '/src/' .. n .. '.lua') end
local surface, connectors = load('surface'), load('connectors')
local raster, edges, planner, plans, builder = load('raster'), load('edges'), load('planner'), load('plans'), load('build')
local materials, shapes, seam = load('road_materials'), load('road_shapes'), load('seam')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster, edges))
seam.set_classify(surface.classify)
planner.set_seam_dependencies(seam, raster); plans.set_seam_dependency(seam); builder.set_seam_dependencies(seam, raster)
plans.set_shapes_dependency(shapes)
local access = surface.engine_access(core)
local function check(v, e) assert(v, core.serialize(e)); return v end
local function log(tag, v) core.log('action', 'ROADS_TRIAL_' .. tag .. ' ' .. (type(v) == 'string' and v or core.serialize(v))) end

local X0, X1, STEP, PROBE_Y = 0, 1800, 24, 40
local function biome(x, y, z)
    local d = core.get_biome_data({x = x, y = y, z = z})
    return d and core.get_biome_name(d.biome) or nil
end
local function fam(name) return materials.family_for_biome(name).id end

local function ground_y(x, z)
    for y = 150, -30, -1 do
        local n = core.get_node({x = x, y = y, z = z}).name
        if n ~= 'air' and n ~= 'ignore' then
            if n:find('water') or n:find('leaves') or n:find('ice') then return nil end
            return y
        end
    end
end

local function build_across(bx)
    local z = 0
    local sx, gx = bx - 32, bx + 32
    local sy, gy = ground_y(sx, z), ground_y(gx, z)
    if not sy or not gy or math.abs(sy - gy) > 24 then return nil, 'no dry ground at the ends' end
    local lo, hi = math.min(sy, gy) - 20, math.max(sy, gy) + 30
    local bounds = {min_x = sx - 24, max_x = gx + 24, min_z = z - 24, max_z = z + 24, min_y = lo, max_y = hi}
    core.load_area({x = bounds.min_x, y = lo, z = bounds.min_z}, {x = bounds.max_x, y = hi, z = bounds.max_z})
    local terrain, err = surface.inspect(bounds, 'roads_trial', access)
    if not terrain then return nil, err end
    local endpoints, e = connectors.endpoints(terrain, {x = sx, y = sy + 1, z = z}, {x = gx, y = gy + 1, z = z},
        access, core.load_area, surface, edges)
    if not endpoints then return nil, e end
    local request = {start = endpoints.start.resolved, goal = endpoints.goal.resolved, provenance = endpoints}
    local search = check(planner.new(terrain, request, {road_material = 'mcl_core:cobble'}))
    local result
    repeat result = search:step({max_expansions = 4000}) until result.status ~= 'running'
    if result.status ~= 'succeeded' then return nil, result.error end
    local lookups = 0
    local function biome_at(x, y, z) lookups = lookups + 1; return biome(x, y, z) end
    local cfg = {road_material = 'mcl_core:cobble', biome_at = biome_at}
    local plan = check(plans.compose(terrain, result.route, cfg))
    local first_lookups = lookups
    local again = check(plans.compose(terrain, result.route, {road_material = 'mcl_core:cobble', biome_at = biome}))
    assert(#again.writes == #plan.writes)
    for i, w in ipairs(plan.writes) do assert(w.name == again.writes[i].name, 'compose is not deterministic') end
    return plan, nil, {sx = sx, gx = gx, lookups = first_lookups}
end

local function census(plan, bx)
    -- Per 8-column bucket relative to the border: counts of each family among road writes.
    local buckets = {}
    for _, w in ipairs(plan.writes) do
        if w.kind == 'road' then
            local f = w.name and materials.family_of(w.name).id or 'cobble'
            local k = math.floor((w.x - bx) / 8) * 8
            buckets[k] = buckets[k] or {}
            buckets[k][f] = (buckets[k][f] or 0) + 1
        end
    end
    local keys = {}
    for k in pairs(buckets) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do log('BUCKET', 'dx=' .. k .. ' ' .. core.serialize(buckets[k])) end
end

local function trial()
    local xs, before = {}, {}
    for x = X0, X1, STEP do xs[#xs + 1] = x; before[#before + 1] = biome(x, PROBE_Y, 0) end
    local missing = 0
    for _, b in ipairs(before) do if b == nil then missing = missing + 1 end end
    log('UNGENERATED_PROBE', {points = #xs, unanswered = missing, sample = {before[1], before[#before]}})
    core.emerge_area({x = X0, y = -32, z = -16}, {x = X1, y = 120, z = 16}, function(_, _, remaining)
        if remaining > 0 then return end
        core.after(0, function()
            local ok, err = xpcall(function()
                local changed, borders = 0, {}
                local after = {}
                for i, x in ipairs(xs) do
                    after[i] = biome(x, PROBE_Y, 0)
                    if after[i] ~= before[i] then
                        changed = changed + 1
                        if changed <= 8 then log('MISMATCH', {x = x, ungenerated = before[i], generated = after[i]}) end
                    end
                end
                log('GENERATED_PROBE', {points = #xs, answers_differing_from_ungenerated = changed})
                for i = 2, #xs do
                    if fam(after[i - 1]) ~= fam(after[i]) then
                        -- Refine to the exact column at the probe height, on generated terrain.
                        local x = xs[i - 1]
                        while x < xs[i] and fam(biome(x, PROBE_Y, 0)) == fam(after[i - 1]) do x = x + 1 end
                        borders[#borders + 1] = {x = x, from = after[i - 1], to = after[i]}
                    end
                end
                log('BORDERS', borders)
                assert(#borders > 0, 'no family border on the probe line; try another seed')
                for _, border in ipairs(borders) do
                    local plan, e, info = build_across(border.x)
                    if plan then
                        local done = false
                        check(builder.new(plan, {now = function() return core.get_us_time() / 1e6 end, after = core.after,
                            load = core.load_area, access = access, classify = surface.classify,
                            has_timer = function(p) return core.get_node_timer(p):is_started() end,
                            write = function(p, n) core.swap_node(p, n) end}, function(berr, metrics)
                            assert(not berr, core.serialize(berr))
                            done = true
                            -- Read the built world and confirm it matches the plan.
                            local world = {}
                            for _, w in ipairs(plan.writes) do
                                if w.kind == 'road' and w.name then
                                    local n = core.get_node({x = w.x, y = w.y, z = w.z})
                                    assert(n.name == w.name, 'built ' .. n.name .. ' planned ' .. w.name)
                                    world[materials.family_of(n.name).id] = (world[materials.family_of(n.name).id] or 0) + 1
                                end
                            end
                            census(plan, border.x)
                            log('PASS', {border = border, lookups = info.lookups, writes = metrics.writes, built_families = world})
                            core.request_shutdown('roads trial complete', false, 0)
                        end))
                        core.after(60, function() if not done then error('build timed out') end end)
                        return
                    end
                    log('BORDER_SKIPPED', {border = border, reason = e})
                end
                error('no border had usable ground')
            end, debug.traceback)
            if not ok then log('FAIL', err); core.request_shutdown('trial failed', false, 0) end
        end)
    end)
end
core.after(0, function()
    local ok, err = xpcall(trial, debug.traceback)
    if not ok then log('FAIL', err); core.request_shutdown('trial failed', false, 0) end
end)
