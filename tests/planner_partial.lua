-- SPDX-License-Identifier: GPL-3.0-or-later
-- Partial routes (#176): a growth search that ends without its goal keeps the best
-- state reached, when the road can plausibly continue from there.
local planner = dofile('src/planner.lua')
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local seam = dofile('src/seam.lua')
local surface = dofile('src/surface.lua')
local fixtures = dofile('tests/terrain.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges))
planner.set_seam_dependencies(seam, raster)
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error(name .. ': ' .. tostring(err)) end
    count = count + 1
end

-- Flat ground over x -30..max_x and z -25..25 with a seamed road ending at the origin
-- and heading east. `shape(x, z)` may return a column status ('water') to block it.
local function world(max_x, shape)
    local t = fixtures.rectangle(-30, max_x, -25, 25, 0)
    t.owner = 'roads'
    for x = -30, max_x do for z = -25, 25 do
        local status = shape and shape(x, z)
        if status then t:set_column(x, z, 0, {status = status}) end
    end end
    local function name_at(p)
        local c = t.get_column(p.x, p.z)
        local e = c.band and c.band[p.y - c.ground_y]
        return e and (e.kind == 'natural' and e.material or 'air')
    end
    local a, b, E = {x = -8, y = 0, z = 0}, {x = -4, y = 0, z = 0}, {x = 0, y = 0, z = 0}
    local surfaces = assert(raster.join(assert(raster.segment(a, b)), assert(raster.segment(b, E)))).columns
    local source = {centerline = {a, b, E}, headings = {0, 0}, expectations = {}, writes = {}}
    local snapshot = {}
    for _, p in ipairs(surfaces) do for y = p.y - 1, p.y + 3 do
        local n = name_at({x = p.x, y = y, z = p.z})
        local c = surface.classify({name = n, param2 = 0}, false)
        source.expectations[#source.expectations + 1] = {x = p.x, y = y, z = p.z, kind = c.kind, material = c.material, protected = false}
        snapshot[#snapshot + 1] = {x = p.x, y = y, z = p.z, name = n, param2 = 0, has_metadata = false, protected = false, has_timer = false}
        if y == p.y then source.writes[#source.writes + 1] = {x = p.x, y = y, z = p.z, kind = 'road'} end
    end end
    local patch = assert(seam.derive(raster, source, surfaces, snapshot, surface.classify))
    for _, c in ipairs(surfaces) do t:set_node(c.x, c.z, c.y - 1, {kind = 'natural', material = 'mcl_core:stone', protected = false}) end
    for _, c in ipairs(surfaces) do t:set_node(c.x, c.z, c.y, {kind = 'natural', material = 'mcl_core:cobble', protected = false}) end
    local roads, top = {}, {}
    for _, c in ipairs(surfaces) do top[c.x .. ':' .. c.z] = c.y end
    for _, p in ipairs(patch.preserved) do
        p.name = name_at(p); p.param2 = 0
        if p.y == top[p.x .. ':' .. p.z] then p.name = 'mcl_core:cobble'; roads[p.x .. ':' .. p.y .. ':' .. p.z] = true end
    end
    local access = {get_node = function(p)
        if roads[p.x .. ':' .. p.y .. ':' .. p.z] then return {name = 'mcl_core:cobble', param2 = 0} end
        local n = name_at(p); return n and {name = n, param2 = 0}
    end, has_metadata = function() return false end, is_protected = function() return false end}
    return t, E, patch, {seam_access = access, seam_has_timer = function() return false end}
end
local function plan(t, E, patch, config, goal_x, mode, extra)
    local g = {x = goal_x, y = 0, z = 0}
    local req = {start = E, goal = g, start_heading = 0, start_seam = patch, provenance = {
        start = {origin = 'growth_seam', requested = {x = 0, y = 0.5, z = 0}, ground = E, resolved = E},
        goal = {requested = {x = g.x, y = 0.5, z = 0}, ground = g, resolved = g}}}
    for k, v in pairs(extra and extra.request or {}) do req[k] = v end
    local c = {seam_access = config.seam_access, seam_has_timer = config.seam_has_timer, partial = mode}
    for k, v in pairs(extra and extra.config or {}) do c[k] = v end
    local search, err = planner.new(t, req, c); assert(search, err and (err.code .. ': ' .. tostring(err.reason)))
    local r
    repeat r = search:step({max_expansions = 500}) until r.status ~= 'running'
    return r
end
local function last(r) return r.route.centerline[#r.route.centerline] end
local function describe(r)
    local s = r.status .. ':'
    for _, p in ipairs(r.route and r.route.centerline or {}) do s = s .. p.x .. ',' .. p.z .. ';' end
    return s
end
local function wall(x1, x2) return function(x) if x >= x1 and x <= x2 then return 'water' end end end

test('without the option nothing changes: a blocked goal fails', function()
    local t, E, patch, config = world(60, wall(32, 35))
    local r = plan(t, E, patch, config, 52, nil)
    assert(r.status == 'failed' and r.error.code == 'bounded_no_route' and not r.route)
end)

test('frontier exhausted at the survey edge: the escape endpoint is kept', function()
    local t, E, patch, config = world(60, wall(32, 35))
    local r = plan(t, E, patch, config, 52, 'escape')
    assert(r.status == 'succeeded' and r.route.partial, r.error and r.error.reason)
    local e = last(r)
    assert(e.x >= 16 and e.x < 32 and math.abs(e.z) >= 20, e.x .. ',' .. e.z)
    assert(r.route.request.goal.x == e.x and r.route.request.goal.z == e.z)
    local g = r.route.request.provenance.goal
    assert(g.resolved.x == e.x and g.ground.z == e.z and g.requested.x == e.x)
    assert(#r.route.centerline >= 3)
end)

test('expansion budget exhausted: the best state reached is kept', function()
    local t, E, patch, config = world(60, nil)
    local r = plan(t, E, patch, config, 56, nil, {config = {max_expansions = 10}})
    assert(r.status == 'failed' and r.error.code == 'expansion_budget')
    r = plan(t, E, patch, config, 56, 'escape', {config = {max_expansions = 10}})
    assert(r.status == 'failed' and r.error.code == 'expansion_budget', 'no survey edge reached: escape refuses')
    r = plan(t, E, patch, config, 56, 'any', {config = {max_expansions = 10}})
    assert(r.status == 'succeeded' and r.route.partial)
    assert(last(r).x >= 16 and last(r).x < 56)
end)

test('a dead end pocket gives no partial, or one well short of the dead end', function()
    -- Enclosed corridor 11 wide ending at x = 44; the goal lies beyond the end.
    local function pocket(x, z) if (x >= 44 and x <= 47) or math.abs(z) >= 6 then return 'water' end end
    local t, E, patch, config = world(60, pocket)
    local r = plan(t, E, patch, config, 52, 'escape')
    assert(r.status == 'failed' and r.error.code == 'bounded_no_route', 'no escape: ' .. describe(r))
    r = plan(t, E, patch, config, 52, 'any')
    assert(r.status == 'succeeded' and r.route.partial, r.error and r.error.reason)
    assert(last(r).x >= 16 and last(r).x <= 44 - 16, 'at least four steps from the dead end: ' .. last(r).x)
    -- A pocket shorter than the minimum advance gives nothing.
    local t2, E2, patch2, config2 = world(60, function(x, z) if (x >= 20 and x <= 23) or math.abs(z) >= 6 then return 'water' end end)
    r = plan(t2, E2, patch2, config2, 52, 'any')
    assert(r.status == 'failed' and r.error.code == 'bounded_no_route' and not r.route)
end)

test('an attachment goal is never partial', function()
    local t, E, patch, config = world(60, wall(32, 35))
    local r = plan(t, E, patch, config, 52, 'escape', {request = {goal_attachment = {version = 1, kind = 'village', headings = {0}}}})
    assert(r.status == 'failed' and not r.route, describe(r))
    r = plan(t, E, patch, config, 52, 'any', {request = {goal_attachment = {version = 1, kind = 'village', headings = {0}}}})
    assert(r.status == 'failed' and not r.route, describe(r))
end)

test('the choice is deterministic', function()
    local t, E, patch, config = world(60, wall(32, 35))
    local first = describe(plan(t, E, patch, config, 52, 'escape'))
    for _ = 1, 3 do assert(describe(plan(t, E, patch, config, 52, 'escape')) == first) end
    local t2, E2, patch2, config2 = world(60, wall(32, 35))
    assert(describe(plan(t2, E2, patch2, config2, 52, 'escape')) == first)
end)

test('an invalid partial mode is refused', function()
    local t, E, patch, config = world(60, nil)
    local g = {x = 52, y = 0, z = 0}
    local req = {start = E, goal = g, start_heading = 0, start_seam = patch, provenance = {
        start = {origin = 'growth_seam', requested = {x = 0, y = 0.5, z = 0}, ground = E, resolved = E},
        goal = {requested = {x = 52, y = 0.5, z = 0}, ground = g, resolved = g}}}
    local s, err = planner.new(t, req, {seam_access = config.seam_access, seam_has_timer = config.seam_has_timer, partial = 'yes'})
    assert(not s and err.code == 'invalid_config')
end)

print('ok - ' .. count .. ' planner partial route tests')
