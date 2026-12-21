-- SPDX-License-Identifier: GPL-3.0-or-later
-- The per-job edge memo must not change any planner result: compare memoized and
-- unmemoized planning (config.memo=false) on varied terrain.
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

local function request(a, b, extra)
    local r = {start = a, goal = b, provenance = {start = {requested = a, ground = a, resolved = a},
        goal = {requested = b, ground = b, resolved = b}}}
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end
local function run(search)
    local r
    repeat r = search:step({max_expansions = 500}) until r.status ~= 'running'
    return r
end
local function describe(r)
    local parts = {r.status, tostring(r.metrics.expansions), tostring(r.metrics.states), tostring(r.metrics.stale_entries)}
    local names = {}
    for name in pairs(r.metrics.rejections) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do parts[#parts + 1] = name .. '=' .. r.metrics.rejections[name] end
    if r.error then parts[#parts + 1] = 'error:' .. r.error.code .. ':' .. tostring(r.error.reason) end
    if r.route then
        parts[#parts + 1] = string.format('cost=%.17g', r.route.cost)
        for _, p in ipairs(r.route.centerline) do parts[#parts + 1] = p.x .. ',' .. p.y .. ',' .. p.z end
        parts[#parts + 1] = table.concat(r.route.headings, '')
        for _, k in ipairs({'length', 'ascent', 'descent', 'max_grade', 'turn_count', 'cut_count', 'fill_count'}) do
            parts[#parts + 1] = k .. '=' .. string.format('%.17g', r.route.metrics[k])
        end
    end
    return table.concat(parts, ' ')
end
-- Plan once with and once without the memo and require identical results.
local function same(terrain, req, config)
    config = config or {}
    local results = {}
    for _, memo in ipairs({false, true}) do
        local c = {}
        for k, v in pairs(config) do c[k] = v end
        c.memo = memo
        local search, err = planner.new(terrain, req, c)
        assert(search, err and (err.code .. ': ' .. tostring(err.reason)))
        assert((search.memo ~= nil) == memo)
        results[#results + 1] = run(search)
    end
    local plain, cached = describe(results[1]), describe(results[2])
    assert(plain == cached, plain .. '\n  differs from\n' .. cached)
    return results[2]
end

local function ground(terrain, x, z) return terrain.get_column(x, z).ground_y end
local function start_goal(terrain, sx, sz, gx, gz)
    return {x = sx, y = ground(terrain, sx, sz), z = sz}, {x = gx, y = ground(terrain, gx, gz), z = gz}
end

test('varied terrain', function()
    local succeeded, failed = 0, 0
    local cases = {
        {name = 'slope', height = function(x) return math.floor(x / 4) end},
        {name = 'bumps', height = function(x, z) return ((x * 7 + z * 3) % 5 == 0) and 1 or 0 end},
        {name = 'hills', height = function(x, z) return math.floor(2.6 * math.sin(x / 5) + 2.2 * math.cos(z / 4)) end},
    }
    for _, case in ipairs(cases) do
        for _, variant in ipairs({'open', 'wall', 'water'}) do
            local t = fixtures.new({min_x = -9, max_x = 41, min_z = -21, max_z = 21})
            for x = -9, 41 do for z = -21, 21 do
                t:set_column(x, z, case.height(x, z))
            end end
            if variant == 'wall' then
                for z = -21, 9 do for x = 18, 20 do t:set_column(x, z, case.height(x, z), {status = 'structure'}) end end
            elseif variant == 'water' then
                for z = -21, 21 do for x = 18, 22 do
                    if z ~= 17 then t:set_column(x, z, case.height(x, z), {status = 'water'}) end
                end end
            end
            for _, goal in ipairs({{32, 0}, {32, 12}, {28, -16}}) do
                local a, b = start_goal(t, 0, 0, goal[1], goal[2])
                local r = same(t, request(a, b))
                if r.status == 'succeeded' then succeeded = succeeded + 1 else failed = failed + 1 end
            end
        end
    end
    assert(succeeded >= 10 and failed >= 1, succeeded .. ' succeeded, ' .. failed .. ' failed')
end)

test('error and budget exits match', function()
    local t = fixtures.rectangle(-9, 41, -21, 21, 0)
    local a, b = start_goal(t, 0, 0, 32, 4)
    local r = same(t, request(a, b), {max_expansions = 5})
    assert(r.error.code == 'expansion_budget')
    r = same(t, request(a, b), {max_states = 20})
    assert(r.error.code == 'state_budget')
    -- Unsurveyed ground and survey edge.
    local small = fixtures.rectangle(-5, 13, -5, 5, 0)
    local goal = {x = 12, y = 0, z = 0}
    same(small, request({x = 0, y = 0, z = 0}, goal))
end)

-- The memo does not re-validate the previous segment inside a join: in a search
-- it was validated as the edge that reached the state. Only compare such states.
local DIRS = {{1, 0}, {1, 1}, {0, 1}, {-1, 1}, {-1, 0}, {-1, -1}, {0, -1}, {1, -1}}
local function reached(t, anchor, state, config)
    local d = DIRS[state.heading + 1]
    local before = edges.evaluate(t, anchor, {i = state.i - d[1], j = state.j - d[2]}, state.heading, config)
    return before.ok
end

-- Different headings and heights at one position: the edge memo key includes
-- both, and the join key includes the heights on each side.
test('headings and heights at the same position', function()
    local t = fixtures.rectangle(-30, 30, -30, 30, 0)
    for x = -30, 30 do for z = -30, 30 do
        t:set_column(x, z, math.floor(x / 4) + (z > 8 and 2 or 0) - ((x + z) % 7 == 0 and 1 or 0))
    end end
    local anchor = {x = 0, z = 0}
    local memo = edges.new_memo()
    local checked, rejected = 0, 0
    for round = 1, 2 do -- second round is answered from the memo
        for i = -3, 3 do for j = -3, 3 do
            for heading = 0, 7 do for out = 0, 7 do
                local state = {i = i, j = j, heading = heading}
                if reached(t, anchor, state, {}) then
                local plain = edges.evaluate(t, anchor, state, out, {})
                local cached = edges.evaluate(t, anchor, state, out, {memo = memo})
                assert(plain.ok == cached.ok and plain.code == cached.code and plain.cost == cached.cost,
                    'edge differs at ' .. i .. ',' .. j .. ' h' .. heading .. '>' .. out
                    .. ': ' .. tostring(plain.code) .. ' ' .. tostring(plain.cost) .. ' vs '
                    .. tostring(cached.code) .. ' ' .. tostring(cached.cost))
                if plain.ok then
                    for k, v in pairs(plain.metrics) do assert(cached.metrics[k] == v, k) end
                    assert(cached.next_state.i == plain.next_state.i and cached.next_state.heading == out)
                    assert(#cached.segment.columns == #plain.segment.columns)
                    for n, c in ipairs(plain.segment.columns) do
                        local d = cached.segment.columns[n]
                        assert(c.x == d.x and c.y == d.y and c.z == d.z)
                    end
                else
                    rejected = rejected + 1
                    assert(plain.reason == cached.reason)
                    local p, q = plain.position, cached.position
                    assert((p == nil) == (q == nil) and (not p or p.x == q.x and p.y == q.y and p.z == q.z),
                        'position differs: ' .. tostring(plain.code))
                end
                checked = checked + 1
                end
            end end
        end end
    end
    assert(checked > 3000 and rejected > 100)
    -- The same position and outgoing heading keep separate entries per incoming
    -- slope and per start height.
    local n = 0
    for _ in pairs(memo.joins) do n = n + 1 end
    assert(n > 8, n)
end)

test('start seam and terminal goal', function()
    local t = fixtures.rectangle(-30, 40, -20, 20, 0)
    for x = -30, 40 do for z = -20, 20 do t:set_column(x, z, (x > 14 and 1 or 0) + (z == 8 and 1 or 0)) end end
    -- A seam of surfaces along the road the planner continues from.
    local surfaces = {}
    for x = -4, 0 do for z = -1, 1 do surfaces[#surfaces + 1] = {x = x, y = 0, z = z} end end
    local seam_info = {surfaces = surfaces}
    local memo = edges.new_memo()
    local checked = 0
    for _, conf in ipairs({{start_seam = seam_info, initial = true}, {start_seam = seam_info, initial = false},
        {start_seam = seam_info, initial = false, terminal_goal = {x = 12, y = 0, z = 0, heading = 0}}}) do
        for i = 0, 5 do for j = -2, 2 do for heading = 0, 7 do for out = 0, 7 do
            local state = {i = i, j = j, heading = heading}
            if i > 0 then -- predecessor (not the start point) was reached
            local c1, c2 = {}, {memo = memo}
            for k, v in pairs(conf) do c1[k] = v; c2[k] = v end
            local plain, cached = edges.evaluate(t, {x = 0, z = 0}, state, out, c1), edges.evaluate(t, {x = 0, z = 0}, state, out, c2)
            assert(plain.ok == cached.ok and plain.code == cached.code and plain.cost == cached.cost,
                'seam edge differs at ' .. i .. ',' .. j .. ' h' .. heading .. '>' .. out)
            checked = checked + 1
            end
        end end end end
    end
    assert(checked > 3 * 1000)
end)

test('growth planning from a seam', function()
    local t = fixtures.rectangle(-30, 60, -25, 25, 0)
    for x = -30, 60 do for z = -25, 25 do t:set_column(x, z, x < 3 and 0 or math.floor(x / 6) + ((x * z) % 11 == 0 and 1 or 0)) end end
    t.owner = 'roads'
    local function name_at(p)
        local c = t.get_column(p.x, p.z)
        local e = c.band and c.band[p.y - c.ground_y]
        return e and (e.kind == 'natural' and e.material or 'air')
    end
    local access = {get_node = function(p) local n = name_at(p); return n and {name = n, param2 = 0} end,
        has_metadata = function() return false end, is_protected = function() return false end}
    local E = {x = 0, y = ground(t, 0, 0), z = 0}
    local a, b = {x = -8, y = ground(t, -8, 0), z = 0}, {x = -4, y = ground(t, -4, 0), z = 0}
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
    local plain_get = access.get_node
    access.get_node = function(p)
        if roads[p.x .. ':' .. p.y .. ':' .. p.z] then return {name = 'mcl_core:cobble', param2 = 0} end
        return plain_get(p)
    end
    local config = {seam_access = access, seam_has_timer = function() return false end}
    for _, goal in ipairs({{40, 8}, {40, -12}, {24, 0}}) do
        local g = {x = goal[1], y = ground(t, goal[1], goal[2]), z = goal[2]}
        local req = request(E, g, {start_heading = 0, start_seam = patch})
        req.provenance.start.origin = 'growth_seam'
        local r = same(t, req, config)
        assert(r.status == 'succeeded', goal[1] .. ',' .. goal[2] .. ': ' .. describe(r))
    end
end)

print('ok - ' .. count .. ' planner memo equivalence tests')
