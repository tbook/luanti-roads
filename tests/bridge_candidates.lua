-- SPDX-License-Identifier: GPL-3.0-or-later
local bridge = dofile('src/bridge_candidates.lua')
local geometry = dofile('src/bridge_geometry.lua')
local dock = dofile('src/dock_candidates.lua')
local surface = dofile('src/surface.lua')

-- Fake world. Ground is stone up to G and air above. The endpoint E sits at
-- (0, G, 0). A column's profile is set by its row and lateral offset from E
-- along the outward direction:
--   'river' : stone to G-2, water at G-1, air above (crossing at deck_y = G)
--   'chasm' : stone to G-5, air above (deep air beneath the deck)
--   nil     : ordinary ground
local G = 8
local MAX_Y = G + 6
local BOUNDS = {min_x=-80, max_x=80, min_z=-80, max_z=80, min_y=0, max_y=MAX_Y}
local BUDGET = bridge.BRIDGE_MAX_OBSERVATIONS
local DIRECTIONS = {{1, 0, 0}, {0, 1, 2}, {-1, 0, 4}, {0, -1, 6}}

-- Rows and lateral offsets are measured from E along (dx, dz), with lateral
-- (-dz, dx), as in bridge_geometry.
local function frame(x, z, dx, dz)
    return (x * dx + z * dz), (-x * dz + z * dx)
end

-- Build fake access for one world. opts: dx, dz, gap(row, lat) -> 'river'|'chasm'|nil,
-- over(row, lat, y) -> name|nil (checked first), nil_at(x,y,z), protected(x,y,z),
-- bounds (optional), flat (every node air, for budget tests).
local function world(opts)
    local reads, read_keys, columns = 0, {}, {}
    local bounds = opts.bounds or BOUNDS
    local function name(x, y, z)
        local row, lat = frame(x, z, opts.dx, opts.dz)
        if opts.flat then return 'air' end
        local o = opts.over and opts.over(row, lat, y)
        if o then return o end
        local kind = opts.gap and opts.gap(row, lat)
        if kind == 'river' then
            if y <= G - 2 then return 'mcl_core:stone' end
            if y == G - 1 then return 'mcl_core:water_source' end
            return 'air'
        end
        if kind == 'chasm' then return y <= G - 5 and 'mcl_core:stone' or 'air' end
        return y <= G and 'mcl_core:stone' or 'air'
    end
    local access = {
        get_node = function(p)
            reads = reads + 1
            local id = p.x .. ':' .. p.y .. ':' .. p.z
            read_keys[id] = (read_keys[id] or 0) + 1
            columns[p.x .. ':' .. p.z] = true
            if opts.nil_at and opts.nil_at(p.x, p.y, p.z) then return nil end
            return {name = name(p.x, p.y, p.z), param2 = 0}
        end,
        has_metadata = function(p) return false end,
        is_protected = function(p)
            return (opts.protected and opts.protected(p.x, p.y, p.z)) or false
        end,
        get_natural_light = function(p)
            return name(p.x, p.y, p.z) == 'air' and 15 or 0
        end,
    }
    local stats = {
        reads = function() return reads end,
        keys = read_keys,
        columns = function() local n = 0 for _ in pairs(columns) do n = n + 1 end return n end,
    }
    return access, stats, {owner = 'roads', bounds = bounds}
end

local function endpoint() return {x=0, y=G, z=0} end

-- Drive a job to completion, asserting that no step performs more reads than
-- its slice allows.
local function finish(job, slice, stats)
    slice = slice or 1000
    while job.status == 'running' do
        local before = stats.reads()
        job:step(slice)
        assert(stats.reads() - before <= slice, 'reads exceed step slice')
    end
    return job
end

-- One timer function is shared so that a cycle's dependencies stay identical.
local function no_timer() return false end

local function discover(opts, options)
    options = options or {}
    local access, stats, terrain = world(opts)
    local cycle = dock.new_cycle()
    local job, err = bridge.new(terrain, options.endpoint or endpoint(),
        {x=opts.dx, z=opts.dz}, access, surface.classify, no_timer, cycle, options.patch, options.geometry or geometry)
    assert(job, err and err.reason)
    return finish(job, options.slice, stats), stats, cycle, access, terrain
end

-- Direct seam patch: full cobble cap at row 1 in the given direction.
local function direct_patch(dx, dz, heading)
    local patch = {endpoint=endpoint(), heading=heading, surfaces={}, preserved={}}
    for side = -1, 1 do
        local p = {x=dx - dz * side, y=G, z=dz + dx * side}
        patch.surfaces[#patch.surfaces + 1] = p
        patch.preserved[#patch.preserved + 1] = {x=p.x, y=G, z=p.z, name='mcl_core:cobble', param2=0}
    end
    return patch
end

local function check_candidate(c, label)
    assert(geometry.evidence(c, BOUNDS, surface.classify), label .. ': evidence rejected candidate')
    assert(c.deck_y == G and c.landing.y == G, label .. ': deck height')
    assert(c.width == 3 and c.material == 'mcl_core:wood' and c.deck_start_row == 2, label .. ': shape')
    assert(c.span == c.length and c.span >= 1 and c.span <= geometry.MAX_SPAN, label .. ': span')
end

-- 1. River with steep banks: found from the routed landing 4 ahead, span 4, in
--    all four directions. Every lateral offset at forward 4 finds the same
--    crossing, so the three nearest offsets rank first.
for _, d in ipairs(DIRECTIONS) do
    local dx, dz = d[1], d[2]
    local job, stats = discover({dx=dx, dz=dz, gap=function(row) return (row >= 6 and row < 10) and 'river' or nil end})
    assert(job.status == 'succeeded', 'river: ' .. tostring(job.error and job.error.code))
    assert(#job.candidates == 3, 'river: expected three candidates, got ' .. #job.candidates)
    local c = job.candidates[1]
    check_candidate(c, 'river')
    assert(c.kind == 'routed' and c.span == 4 and c.forward == 4 and c.lateral == 0, 'river: nearest routed crossing')
    assert(c.landing.x == 4 * dx and c.landing.z == 4 * dz and c.heading == d[3], 'river: landing and heading')
    assert(job.candidates[2].lateral == -4 and job.candidates[3].lateral == 4, 'river: deterministic lateral tie-break')
    for _, cand in ipairs(job.candidates) do assert(cand.span == 4) end
    assert(stats.reads() > 0)
end

-- 2. Dry chasm: air beneath the deck, found with the same span.
do
    local job = discover({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 10) and 'chasm' or nil end})
    assert(job.status == 'succeeded' and #job.candidates == 3, 'chasm: found')
    check_candidate(job.candidates[1], 'chasm')
    assert(job.candidates[1].span == 4)
end

-- 3. Span limit: MAX_SPAN is accepted, one more row is rejected as too wide.
do
    local ok = discover({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 22) and 'river' or nil end})
    assert(#ok.candidates > 0 and ok.candidates[1].span == geometry.MAX_SPAN, 'span limit accepted')
    local wide = discover({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 23) and 'river' or nil end})
    assert(wide.status == 'succeeded' and #wide.candidates == 0, 'too-wide gap has no candidate')
    local huge = discover({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 40) and 'river' or nil end})
    assert(huge.status == 'succeeded' and #huge.candidates == 0, 'very wide gap has no candidate')
end

-- 4. Cave: solid stone above the deck in gap columns, so the open-sky check fails.
do
    local cave = discover({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 10) and 'river' or nil end,
        over=function(row, lat, y) if row >= 6 and row < 10 and y == G + 5 then return 'mcl_core:stone' end end})
    assert(cave.status == 'succeeded' and #cave.candidates == 0, 'cave has no candidate')
end

-- 5. Lava 2-4 nodes below the deck: no candidate.
do
    local lava = discover({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 10) and 'river' or nil end,
        over=function(row, lat, y) if row >= 6 and row < 10 and y == G - 3 then return 'mcl_core:lava_source' end end})
    assert(lava.status == 'succeeded' and #lava.candidates == 0, 'lava below deck has no candidate')
end

-- 6. A narrower crossing found by a lateral offset ranks first by span.
--    Wide zone (lateral <= 2) spans 4; narrow zone (lateral >= 3) spans 2.
do
    local function gap(row, lat)
        if lat <= 2 and row >= 6 and row < 10 then return 'river' end
        if lat >= 3 and row >= 6 and row < 8 then return 'river' end
    end
    local job = discover({dx=1, dz=0, gap=gap})
    assert(job.status == 'succeeded' and #job.candidates == 3)
    local first = job.candidates[1]
    check_candidate(first, 'narrow')
    assert(first.span == 2 and first.lateral == 4 and first.forward == 4, 'narrow lateral crossing ranks first')
    assert(job.candidates[2].span == 2 and job.candidates[2].lateral == 8)
    assert(job.candidates[3].span == 2 and job.candidates[3].lateral == 12)
end

-- 7. Direct site ranks first even when a routed crossing is shorter.
do
    local job = discover({dx=1, dz=0, gap=function(row, lat)
        if lat <= 2 and row >= 2 and row < 10 then return 'river' end
        if lat >= 3 and row >= 6 and row < 8 then return 'river' end
    end}, {patch=direct_patch(1, 0, 0)})
    assert(job.status == 'succeeded' and #job.candidates == 3, 'direct: count')
    local direct = job.candidates[1]
    assert(direct.kind == 'direct' and direct.span == 8 and direct.landing.x == 0 and direct.landing.z == 0, 'direct first')
    assert(direct.heading == 0 and direct.forward == 0 and direct.lateral == 0)
    assert(job.candidates[2].kind == 'routed' and job.candidates[2].span == 2 and job.candidates[2].lateral == 4)
    check_candidate(direct, 'direct')
    assert(geometry.direct_join(direct, direct_patch(1, 0, 0)))
end

-- 8. Protected or metadata-bearing headroom ends the site, not the job.
do
    local job = discover({dx=1, dz=0, gap=function(row, lat) return (lat == 0 and row >= 6 and row < 10) and 'river' or nil end,
        protected=function(x, y, z) return x == 6 and y == G + 1 and z == 0 end})
    assert(job.status == 'succeeded')
    for _, c in ipairs(job.candidates) do assert(c.lateral ~= 0, 'protected headroom must fail lateral 0') end
end

-- 9. Unknown nodes fail closed: the site over a nil node is dropped, the others survive.
do
    local job = discover({dx=1, dz=0, gap=function(row, lat) return (row >= 6 and row < 10) and 'river' or nil end,
        nil_at=function(x, y, z) return x == 10 and z == 0 end})
    assert(job.status == 'succeeded', 'unknown node: job still succeeds')
    assert(#job.candidates == 3)
    for _, c in ipairs(job.candidates) do assert(c.lateral ~= 0, 'nil far-bank node must fail lateral 0') end
end

-- 10. Observation budget: a flat world reads every deck column to the top of a
--     tall window, so the job fails with observation_budget and no candidates.
do
    local tall = {min_x=-80, max_x=80, min_z=-80, max_z=80, min_y=0, max_y=G + 1200}
    -- Ground at the landings (rows 0-4), then an open chasm from row 6 on, so
    -- every site walks far and reads its tall light columns.
    local chasm = {dx=1, dz=0, bounds=tall, gap=function(row) return row >= 6 and row < 12 and 'chasm' or nil end}
    local job, stats, cycle, access, terrain = discover(chasm)
    assert(job.status == 'failed' and job.error.code == 'observation_budget', 'budget: failed')
    assert(not job.error.reason:find('%.lua'), 'budget: reason has no source path')
    assert(#job.candidates == 0, 'budget: no partial candidates')
    assert(job.metrics.observations == BUDGET and stats.reads() == BUDGET, 'budget: exact spend')
    local after = assert(bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify,
        no_timer, cycle, nil, geometry))
    finish(after, 1000, stats)
    assert(after.status == 'failed' and after.error.code == 'observation_budget' and after.metrics.observations == 0,
        'budget is shared across the cycle')
end

-- 11. Resumable: step(1) gives the same candidates and spend as step(1000).
do
    local gap = function(row, lat) return (row >= 6 and row < 10) and 'river' or nil end
    local slow = discover({dx=1, dz=0, gap=gap}, {slice=1})
    local fast = discover({dx=1, dz=0, gap=gap}, {slice=1000})
    assert(slow.status == 'succeeded' and fast.status == 'succeeded')
    assert(#slow.candidates == #fast.candidates and slow.metrics.observations == fast.metrics.observations)
    for i, c in ipairs(slow.candidates) do
        local f = fast.candidates[i]
        assert(c.span == f.span and c.lateral == f.lateral and c.landing.x == f.landing.x and c.landing.z == f.landing.z)
        assert(#c.observations == #f.observations)
    end
end

-- 12. Reads stay within the named nodes, far below a full-column scan. Every
--     observation the candidate carries was read, and the reads are a small
--     fraction of the full-column height across the touched columns.
do
    local job, stats = discover({dx=1, dz=0, gap=function(row, lat) return (row >= 6 and row < 10) and 'river' or nil end}, {slice=7})
    local c = job.candidates[1]
    for _, p in ipairs(c.observations) do
        assert(stats.keys[p.x .. ':' .. p.y .. ':' .. p.z], 'observation was not read')
    end
    local height = MAX_Y - 0 + 1
    assert(stats.reads() * 2 < stats.columns() * height,
        'reads ' .. stats.reads() .. ' should be well below ' .. stats.columns() * height)
end

-- 13. Cancel and cycle rules: one active job per cycle, dependencies may not
--     change, and cancel clears candidates and frees the cycle.
do
    local access, stats, terrain = world({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 10) and 'river' or nil end})
    local cycle = dock.new_cycle()
    local timer = no_timer
    local job = assert(bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, timer, cycle, nil, geometry))
    local concurrent, err = bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, timer, cycle, nil, geometry)
    assert(not concurrent and err.code == 'invalid_config')
    job:step(3)
    assert(job.status == 'running')
    job:cancel()
    assert(job.status == 'failed' and job.error.code == 'cancelled' and #job.candidates == 0)
    local again = assert(bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, timer, cycle, nil, geometry))
    finish(again, 1000, stats)
    assert(again.status == 'succeeded' and #again.candidates == 3, 'a cancelled cycle frees its job slot')
    local changed, cerr = bridge.new(terrain, endpoint(), {x=1, z=0}, access, function(n, m) return surface.classify(n, m) end,
        timer, cycle, nil, geometry)
    assert(not changed and cerr.code == 'invalid_config' and cerr.reason == 'discovery cycle dependencies changed')
end

-- 14. Invalid configuration fails before any read.
do
    local access, stats, terrain = world({dx=1, dz=0})
    local job, err = bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, no_timer, {}, nil, nil)
    assert(not job and err.code == 'invalid_config')
    local job2 = assert(bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, no_timer,
        dock.new_cycle(), nil, geometry))
    job2:step(0)
    assert(job2.status == 'failed' and job2.error.code == 'invalid_config')
    assert(stats.reads() == 0)
end

-- 15. Plateau: the landing column at forward 4 rises to G+5, above the scan
--     window, and the far bank is raised to G+4 to match. The natural top is G+5,
--     so the node at deck_y+1 is solid and the routed landing is rejected. The
--     tall bounds keep the window precheck from rejecting it first.
do
    local tall = {min_x=-80, max_x=80, min_z=-80, max_z=80, min_y=0, max_y=G + 12}
    local job = discover({dx=1, dz=0, bounds=tall, gap=function(row) return (row >= 6 and row < 10) and 'river' or nil end,
        over=function(row, lat, y)
            if row == 4 and lat == 0 and (y == G + 4 or y == G + 5) then return 'mcl_core:stone' end
            if row >= 10 and y <= G + 4 then return 'mcl_core:stone' end
        end})
    assert(job.status == 'succeeded')
    for _, c in ipairs(job.candidates) do
        assert(not (c.kind == 'routed' and c.forward == 4 and c.lateral == 0), 'plateau at deck_y+1 must reject the landing')
    end
end

-- 16. Cross-site memoization: lateral sites overlap, so no node is read twice.
do
    local job, stats = discover({dx=1, dz=0, gap=function(row) return (row >= 6 and row < 10) and 'river' or nil end})
    local most = 0
    for _, n in pairs(stats.keys) do if n > most then most = n end end
    assert(most == 1, 'a node was read ' .. most .. ' times')
    assert(stats.reads() == job.metrics.observations)
end

-- 17. Memo keyed to coverage: a reused cycle token with the same bounds spends
--     nothing, and changed bounds drop the memo and re-read the same work.
do
    local gap = function(row) return (row >= 6 and row < 10) and 'river' or nil end
    local job, stats, cycle, access, terrain = discover({dx=1, dz=0, gap=gap})
    local first_reads = stats.reads()
    local again = assert(bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, no_timer, cycle, nil, geometry))
    finish(again, 1000, stats)
    assert(again.status == 'succeeded' and again.metrics.observations == 0 and stats.reads() == first_reads,
        'same coverage reuses the memo')
    local moved = {owner='roads', bounds={min_x=-80, max_x=79, min_z=-80, max_z=80, min_y=0, max_y=MAX_Y}}
    local third = assert(bridge.new(moved, endpoint(), {x=1, z=0}, access, surface.classify, no_timer, cycle, nil, geometry))
    finish(third, 1000, stats)
    assert(third.status == 'succeeded' and third.metrics.observations == job.metrics.observations,
        'changed bounds drop the memo')
    assert(#third.candidates == #job.candidates and stats.reads() == first_reads + job.metrics.observations)
end

-- 18. Cancel clears the memo: a re-run on the same cycle costs what a fresh run
--     costs, not less.
do
    local gap = function(row) return (row >= 6 and row < 10) and 'river' or nil end
    local reference = discover({dx=1, dz=0, gap=gap})
    local access, stats, terrain = world({dx=1, dz=0, gap=gap})
    local cycle = dock.new_cycle()
    local job = assert(bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, no_timer, cycle, nil, geometry))
    job:step(60)
    assert(job.metrics.observations > 0 and job.status == 'running')
    job:cancel()
    local again = assert(bridge.new(terrain, endpoint(), {x=1, z=0}, access, surface.classify, no_timer, cycle, nil, geometry))
    finish(again, 1000, stats)
    assert(again.status == 'succeeded' and #again.candidates == 3, 'rerun after cancel succeeds')
    assert(again.metrics.observations == reference.metrics.observations, 'cancel must clear the memo')
end

-- 19. Direct-site gating: a missing cap, a surface beyond row 1, or a failed
--     direct_join each drop the direct site and leave the routed sites.
do
    local gap = function(row, lat)
        if lat <= 2 and row >= 2 and row < 10 then return 'river' end
        if lat >= 3 and row >= 6 and row < 8 then return 'river' end
    end
    local function no_direct(job, label)
        assert(job.status == 'succeeded', label .. ': status')
        for _, c in ipairs(job.candidates) do assert(c.kind ~= 'direct', label .. ': direct site must be dropped') end
        assert(#job.candidates == 3 and job.candidates[1].kind == 'routed', label .. ': routed sites remain')
    end
    local function without_side_one(patch)
        local out = {endpoint=patch.endpoint, heading=patch.heading, surfaces={}, preserved={}}
        for _, p in ipairs(patch.surfaces) do if p.z ~= 1 then out.surfaces[#out.surfaces + 1] = p end end
        for _, p in ipairs(patch.preserved) do if p.z ~= 1 then out.preserved[#out.preserved + 1] = p end end
        return out
    end
    no_direct(discover({dx=1, dz=0, gap=gap}, {patch=without_side_one(direct_patch(1, 0, 0))}), 'missing cap')
    local beyond = direct_patch(1, 0, 0)
    beyond.surfaces[#beyond.surfaces + 1] = {x=2, y=G, z=0}
    no_direct(discover({dx=1, dz=0, gap=gap}, {patch=beyond}), 'surface beyond row 1')
    local forced = setmetatable({direct_join=function() return nil, 'forced' end}, {__index=geometry})
    no_direct(discover({dx=1, dz=0, gap=gap}, {patch=direct_patch(1, 0, 0), geometry=forced}), 'direct_join failure')
end

-- 20. Ragged banks and plants under the deck (issue #155). The river fills rows
--     6..13, so only the forward-4 sites (landing row 4, deck rows 6..13, far row 14)
--     can cross. `over` raises ground to deck level in chosen deck lanes.
do
    local STONE, GRASS = 'mcl_core:stone', 'mcl_core:dirt_with_grass'
    local function lateral0(job)
        for _, c in ipairs(job.candidates) do
            if c.landing.x == 4 and c.landing.z == 0 then return c end
        end
    end
    local river = function(row) return (row >= 6 and row < 14) and 'river' or nil end
    -- ground(row, lat) -> true makes the column solid up to deck level.
    local function ragged(ground, extra, protected)
        return discover({dx=1, dz=0, gap=river, protected=protected, over=function(row, lat, y)
            if ground(row, lat) and y <= G then return y == G and GRASS or STONE end
            return extra and extra(row, lat, y) or nil
        end})
    end
    local function accepted(job, label)
        local c = lateral0(job)
        assert(c and c.span == 8 and c.deck_y == G, label .. ': site should qualify')
        check_candidate(c, label)
        return c
    end
    local function refused(job, label) assert(not lateral0(job), label .. ': site should be refused') end

    accepted(ragged(function(row, lat) return false end), 'baseline')
    accepted(ragged(function(row, lat) return lat == 1 and (row == 6 or row == 7) end), 'ragged near bank')
    accepted(ragged(function(row, lat) return lat == -1 and (row == 6 or row == 7) end), 'ragged near bank, other side')
    accepted(ragged(function(row, lat) return lat == 0 and row >= 11 and row <= 13 end), 'ragged far bank')
    accepted(ragged(function(row, lat) return (lat == 1 and row <= 7) or (lat == -1 and row >= 12) end), 'both banks')
    -- A slot narrower than the deck is not a gap, however long.
    refused(ragged(function(row, lat) return lat ~= 0 end), '1-wide trench along the span')
    refused(ragged(function(row, lat) return lat == 1 end), 'two-lane-wide notch')
    refused(ragged(function(row, lat) return lat == 1 and row == 9 end), 'isolated mid-span ground')
    refused(ragged(function(row, lat) return lat == 1 and (row == 6 or row == 9) end), 'near ground then isolated ground')
    refused(ragged(function(row, lat) return lat == 1 and row >= 7 and row <= 12 end), 'ground that stops short of the far bank')
    -- The near bank may run on past the approach cap (alignment of the 4-node grid):
    -- leading ground rows become deck (the three-row limit is tested in bridge_geometry).
    accepted(ragged(function(row, lat) return row == 6 end), 'one leading ground row')
    -- A full ground row is a far bank: the bridge ends there, it is not crossed.
    local short = lateral0(ragged(function(row, lat) return row == 8 end))
    assert(short and short.span == 2, 'a full ground row ends the span')
    refused(ragged(function(row, lat) return lat == 1 and row == 6 end, function(row, lat, y)
        if lat == 1 and row == 6 and y == G + 1 then return 'mcl_core:stone' end
    end), 'ground without headroom')
    -- A protected ragged node is refused; the same node unprotected is accepted.
    refused(ragged(function(row, lat) return lat == 1 and row == 6 end, nil,
        function(x, y, z) return x == 6 and y == G and z == 1 end), 'protected ragged node')
    -- Plants under the deck: a single plant stays, a trunk rejects.
    local function under(row, lat, name) return function(r, l, y) if r == row and l == lat and y == G - 1 then return name end end end
    accepted(ragged(function() return false end, under(8, 1, 'mcl_flowers:dandelion')), 'single plant under the deck')
    refused(ragged(function() return false end, under(8, 1, 'mcl_core:tree')), 'trunk under the deck')
    refused(ragged(function() return false end, under(8, 1, 'mcl_core:leaves')), 'leaves under the deck')
    -- A two-node plant: the plank replaces its top, so the bottom half is cleared.
    local pair = function(r, l, y)
        if r == 8 and l == 1 then
            if y == G - 1 then return 'mcl_flowers:double_grass' elseif y == G then return 'mcl_flowers:double_grass_top' end
        end
    end
    local c = accepted(ragged(function() return false end, pair), 'paired plant under the deck')
    local ev = assert(geometry.evidence(c, BOUNDS, surface.classify))
    assert(#ev.clears == 1 and ev.clears[1].x == 8 and ev.clears[1].y == G - 1 and ev.clears[1].z == 1, 'bottom half is cleared')
    refused(ragged(function() return false end, function(r, l, y)
        if r == 8 and l == 1 and y == G - 1 then return 'mcl_flowers:double_grass' end
    end), 'bottom half without its top')
    -- A direct bridge with ragged ground in row 2 of one lane.
    do
        local job = discover({dx=1, dz=0, gap=function(row, lat) return (row >= 2 and row < 8 and lat <= 2) and 'river' or nil end,
            over=function(row, lat, y) if lat == 1 and (row == 2 or row == 3) and y <= G then return y == G and GRASS or STONE end end},
            {patch=direct_patch(1, 0, 0)})
        local c = job.candidates[1]
        assert(c and c.kind == 'direct' and c.span == 6, 'direct bridge with a ragged row 2')
        check_candidate(c, 'direct ragged')
    end
    -- A 1x1 pit in a flat plain is not a bridge site; a one-row gap across the deck is.
    refused(discover({dx=1, dz=0, gap=function(row, lat) return (row == 6 and lat == 0) and 'river' or nil end}), '1x1 pit')
    local row_gap = discover({dx=1, dz=0, gap=function(row) return row == 6 and 'river' or nil end})
    assert(lateral0(row_gap) and lateral0(row_gap).span == 1, 'a one-row gap qualifies')
    local seasons = function(r, l, y)
        if r == 8 and l == 1 then
            if y == G - 1 then return 'seasons:double_grass_spring' elseif y == G then return 'seasons:double_grass_top_spring' end
        end
    end
    accepted(ragged(function() return false end, seasons), 'seasons paired plant under the deck')
    refused(ragged(function() return false end, pair, function(x, y, z) return x == 8 and y == G - 1 and z == 1 end),
        'protected bottom half of a paired plant')
    -- Square banks report no clears.
    assert(#assert(geometry.evidence(accepted(ragged(function() return false end), 'square'), BOUNDS, surface.classify)).clears == 0)
end

-- 9. Forward-reachable landings rank before landings that need a loop (#157).
--    Seam equal to the deck: the loop set is (forward, |lateral|) 4/4, 4/8,
--    4/12, 8/8, 8/12 on both sides, in every deck direction.
local function key_set(list)
    local set = {}
    for _, k in ipairs(list) do set[k] = true end
    return set
end
local function check_reach_set(reach, loop_keys, label)
    local set = key_set(loop_keys)
    for f = 4, 32, 4 do for l = -12, 12, 4 do
        assert(reach(f, l) == not set[f .. ':' .. l], ('%s: (%d,%d)'):format(label, f, l))
    end end
end
do
    local aligned = {'4:-12', '4:-8', '4:-4', '4:4', '4:8', '4:12', '8:-12', '8:-8', '8:8', '8:12'}
    for _, d in ipairs(DIRECTIONS) do
        check_reach_set(bridge.reachable_set(d[3], d[3]), aligned, 'seam equals deck ' .. d[3])
        -- A sideways seam (+2, lateral positive) reaches (8,8) in three steps.
        check_reach_set(bridge.reachable_set((d[3] + 2) % 8, d[3]), {'4:-12', '4:-8', '4:-4', '4:0', '4:4',
            '4:8', '4:12', '8:-12', '8:-8', '8:-4', '8:0', '12:-12', '12:-8', '12:-4', '12:0', '16:-12', '16:-8', '16:-4'},
            'sideways seam ' .. d[3])
        -- A seam facing backwards reaches nothing.
        check_reach_set(bridge.reachable_set((d[3] + 4) % 8, d[3]), (function()
            local all = {}
            for f = 4, 32, 4 do for l = -12, 12, 4 do all[#all + 1] = f .. ':' .. l end end
            return all
        end)(), 'backward seam ' .. d[3])
    end
    assert(bridge.reachable_set(nil, 0) == nil and bridge.reachable_set(8, 0) == nil
        and bridge.reachable_set(1.5, 0) == nil, 'invalid seam heading has no set')
end

-- Routed seam patch: heading only, no direct seam.
local function seam_patch(heading)
    return {endpoint=endpoint(), heading=heading, surfaces={}, preserved={}}
end
-- Water across lateral lanes lo..hi between rows from..to-1; combined by either.
local function band(lo, hi, from, to)
    return function(row, lat)
        if lat >= lo and lat <= hi and row >= from and row < to then return 'river' end
    end
end
local function either(a, b)
    return function(row, lat) return a(row, lat) or b(row, lat) end
end

-- (8,8) and (12,0) qualify at equal span 4: (12,0) ranks first, in every direction.
for _, d in ipairs(DIRECTIONS) do
    local gap = either(band(7, 9, 10, 14), band(-1, 1, 14, 18))
    local job = discover({dx=d[1], dz=d[2], gap=gap}, {patch=seam_patch(d[3])})
    assert(job.status == 'succeeded' and #job.candidates == 2, 'equal span: count in direction ' .. d[3])
    local first, second = job.candidates[1], job.candidates[2]
    check_candidate(first, 'equal span first')
    assert(first.forward == 12 and first.lateral == 0 and first.span == 4, 'equal span: (12,0) first')
    assert(second.forward == 8 and second.lateral == 8 and second.span == 4, 'equal span: (8,8) second')
end

-- (8,8) with the shorter span still ranks after (12,0).
do
    local gap = either(band(7, 9, 10, 12), band(-1, 1, 14, 18))
    local job = discover({dx=1, dz=0, gap=gap}, {patch=seam_patch(0)})
    assert(job.status == 'succeeded' and #job.candidates == 2, 'shorter loop: count')
    assert(job.candidates[1].forward == 12 and job.candidates[1].span == 4, 'shorter loop: (12,0) first')
    assert(job.candidates[2].forward == 8 and job.candidates[2].lateral == 8 and job.candidates[2].span == 2, 'shorter loop: (8,8) second')
end

-- A landing that needs a loop is still returned when it is the only one.
do
    local job = discover({dx=1, dz=0, gap=band(7, 9, 10, 12)}, {patch=seam_patch(0)})
    assert(job.status == 'succeeded' and #job.candidates == 1, 'only loop landing is returned')
    assert(job.candidates[1].forward == 8 and job.candidates[1].lateral == 8, 'only loop landing: (8,8)')
end

-- Three span-2 landings that need a loop do not cut the reachable (12,0), span 4.
do
    local gap = either(either(band(3, 5, 6, 8), band(7, 9, 6, 8)), either(band(7, 9, 10, 12), band(-1, 1, 14, 18)))
    local job = discover({dx=1, dz=0, gap=gap}, {patch=seam_patch(0)})
    assert(job.status == 'succeeded' and #job.candidates == 3, 'not cut: count')
    assert(job.candidates[1].forward == 12 and job.candidates[1].lateral == 0, 'not cut: (12,0) kept first')
    for i = 2, 3 do assert(job.candidates[i].span == 2, 'not cut: loop landings follow') end
end

-- No usable seam heading (missing, or facing backwards): order stays span first.
for _, heading in ipairs({false, 4}) do
    local gap = either(band(7, 9, 10, 12), band(-1, 1, 14, 18))
    local job = discover({dx=1, dz=0, gap=gap}, {patch=seam_patch(heading or nil)})
    assert(job.status == 'succeeded' and #job.candidates == 2, 'no seam: count')
    assert(job.candidates[1].forward == 8 and job.candidates[1].span == 2, 'no seam: span order')
    assert(job.candidates[2].forward == 12 and job.candidates[2].span == 4, 'no seam: span order second')
end

print('bridge candidate tests passed')
