-- SPDX-License-Identifier: GPL-3.0-or-later
-- Tracks (#177) through the real growth service, composer and builder over a simulated ridge: a one-node-wide
-- track climbs and descends, both joins are level, every step can be walked, and the next cycle grows on.
local fixture = dofile('tests/growth_fixture.lua')
local raster = dofile('src/raster.lua')
local seam = dofile('src/seam.lua')
local build = dofile('src/build.lua')
local surface = dofile('src/surface.lua')
local materials = dofile('src/road_materials.lua')
local walk = dofile('tests/track_walk.lua')
build.set_seam_dependencies(seam, raster); seam.set_canonical_name(surface.canonical)
build.set_dock_dependency(dofile('src/dock_geometry.lua')); build.set_bridge_dependency(dofile('src/bridge_geometry.lua'))
local STONE = fixture.STONE
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('growth track '..name..': '..tostring(err)) end
    count = count + 1
end
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end

local function fail_job()
    return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'scripted'},
        metrics = {expansions = 7}} end, cancel = function() end}
end
-- Ordinary planner attempts fail, as they do where the road is too steep; tracks run for real.
local function fail_ordinary(h)
    h.planner_wrap = function(job, _, request)
        if request.bridge or request.terminal_dock then return job end
        return fail_job()
    end
end
-- Ground height by distance dx ahead of the road end (the plain before it stays level and low).
local RIDGE = function(dx) if dx <= 4 then return 0 elseif dx <= 12 then return dx - 4 elseif dx <= 15 then return 8
    elseif dx <= 23 then return 23 - dx else return 0 end end
local function world(h, endpoint, profile)
    setmetatable(h.nodes, {__index = function(_, k)
        local x, y = k:match('^(-?%d+):(-?%d+):')
        x, y = tonumber(x), tonumber(y)
        if y > 0 and y <= profile(x - endpoint.x) then return {name = STONE, param2 = 0} end
    end})
end

local function node(h, p) return h.nodes[p.x..':'..p.y..':'..p.z] or {name = 'air', param2 = 0} end
-- The built road cells of the world beside and under a track: the track itself, the seam end and the far road.
local function built_cells(h, record)
    local cells = {}
    local function add(p) local n = node(h, p); cells[p.x..':'..p.z] = {x = p.x, y = p.y, z = p.z, name = n.name, param2 = n.param2} end
    for _, p in ipairs(record.track.path) do add(p) end
    return cells
end

local function build_track(options)
    local h = fixture.harness({track = true})
    local id = h.adopted()
    local endpoint = h.road(id).endpoint
    world(h, endpoint, RIDGE)
    fail_ordinary(h)
    local plan
    h.compose_override = function(p) plan = copy(p); return p end
    return h, id, endpoint, function() assert(h.run_cycle(id)); return plan end
end

test('a track climbs and descends a ridge, can be walked both ways, and the road grows on from its far end', function()
    local h, id, endpoint, run = build_track()
    local plan = run()
    local road = h.road(id)
    assert(road.state == 'open', road.state..' '..tostring(road.stop and road.stop.reason))
    local a = road.attempts[#road.attempts]
    local last = a.targets[#a.targets]
    assert(last.kind == 'track' and last.outcome == 'composed', last.kind..' '..last.outcome)
    assert(a.track.length >= 20 and a.track.climb == 8 and a.track.ran, 'status carries the track summary: '..tostring(a.track.length)..' '..tostring(a.track.climb))
    assert(h.builds == 1 and plan.version == 6)
    local record = h.growth_store:load_record(road.last_segment_id)
    local path = record.track.path
    assert(#record.centerline == 1 and #record.headings == 0 and record.track.version == 1)
    assert(#dofile('src/road_destinations.lua').runs(record) == 0, 'no road joins onto a track')
    assert(#record.track.far.headings == 2 and road.endpoint.x > endpoint.x + 24)
    -- The cells in the world: one node wide, cobble family, shaped as the path dictates, with headroom.
    local cells = built_cells(h, record)
    local stairs, directions = 0, {}
    for _, p in ipairs(path) do
        local n = cells[p.x..':'..p.z]
        assert(materials.is_road(n.name), 'no road at '..p.x..','..p.y..','..p.z)
        if materials.is_road_stair(n.name) then stairs = stairs + 1; directions[n.param2] = true end
        for dy = 1, 3 do assert(node(h, {x = p.x, y = p.y + dy, z = p.z}).name == 'air', 'headroom at '..p.x..','..p.z) end
        assert(not materials.is_road(node(h, {x = p.x, y = p.y + 1, z = p.z}).name))
    end
    assert(stairs >= 14 and directions[1] and directions[3], 'stairs rise to +x on the way up and to -x on the way down')
    -- Level joins: the first cell beside the old road end, the last beside the far road.
    local first, finish = path[1], path[#path]
    assert(first.y == endpoint.y)
    local start_cells = {}
    for _, p in ipairs(record.start_seam.surfaces) do
        local n = node(h, p); start_cells[p.x..':'..p.z] = {x = p.x, y = p.y, z = p.z, name = n.name, param2 = n.param2}
    end
    local far_cells = {}
    for i = 1, #record.track.far.headings do
        for _, p in ipairs(raster.segment(record.track.far.centerline[i], record.track.far.centerline[i + 1]).columns) do
            local n = node(h, p); far_cells[p.x..':'..p.z] = {x = p.x, y = p.y, z = p.z, name = n.name, param2 = n.param2}
        end
    end
    local function touches(p, map)
        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            local c = map[(p.x + d[1])..':'..(p.z + d[2])]
            if c then assert(c.y == p.y, 'join is not level at '..p.x..','..p.z); return true end
        end
        return false
    end
    assert(touches(first, start_cells) and touches(finish, far_cells))
    -- Every step beside the track, walked from any side: track to track, to the old road and to the far road.
    local all = {}
    for k, c in pairs(start_cells) do all[k] = c end
    for k, c in pairs(far_cells) do all[k] = c end
    for k, c in pairs(cells) do all[k] = c end
    for _, p in ipairs(path) do
        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            local n, c = all[(p.x + d[1])..':'..(p.z + d[2])], all[p.x..':'..p.z]
            if n then assert(walk.step(c, n) and walk.step(n, c), 'a jump at '..p.x..','..p.y..','..p.z) end
        end
    end
    -- The next growth cycle starts from the far seam with the real planner.
    h.restart()   -- the record, its footprint and the far seam come back from storage
    local from = copy(road.endpoint)
    h.planner_wrap, h.compose_override = nil, nil
    h.column_override = function(x) if x > from.x + 40 then return nil end end
    h.on_planner = function(_, request) assert(request.start.x == from.x and request.start.z == from.z) end
    assert(h.run_cycle(id))
    local after = h.road(id)
    assert(after.state == 'open' and after.revision > road.revision and h.builds == 2, tostring(after.stop and after.stop.reason))
    assert(after.attempts[#after.attempts].targets[1].kind ~= 'track')
    -- Status names the track.
    local commands = dofile('src/commands.lua')
    local text = commands.growth_summary(h.growth:status(id))
    assert(text:find('rack'), text)
end)

test('the builder rejects a tampered track and writes nothing', function()
    local h, _, _, run = build_track()
    local plan = run()
    local function builder(p)
        return build.new(p, {now = function() return 0 end, after = function() end, load = function() end, access = h.access,
            classify = surface.classify, has_timer = function() return false end, write = function() error('no write expected') end,
            guard = function() return 'ok' end}, function() end)
    end
    local function tampered(edit)
        local p = copy(plan)
        edit(p)
        p.request.track = copy(p.track)
        local started, err = builder(p)
        assert(not started and err and err.code == 'build_failed', 'accepted a tampered track')
    end
    local pristine = builder(plan)   -- seam and ops are the ones the service built with; construction is only scheduled
    assert(pristine, 'the untouched plan is accepted')
    local mid = math.floor(#plan.track.path / 2)
    tampered(function(p) for i = mid, #p.track.path do p.track.path[i].y = p.track.path[i].y + 2 end end)   -- a two-node step
    tampered(function(p) table.remove(p.track.path, mid) end)                                                 -- a gap
    tampered(function(p) p.track.path[mid + 1] = copy(p.track.path[mid - 1]) end)                            -- a reused column
    tampered(function(p) table.remove(p.track.path, 1) end)                                                  -- not at the road end
    tampered(function(p) p.track.path[#p.track.path].x = p.track.path[#p.track.path].x - 1 end)             -- off the far road
    tampered(function(p) p.track.far.headings[2] = (p.track.far.headings[2] + 3) % 8 end)                    -- the far road bends too much
    local bad = copy(plan)
    bad.track = nil
    assert(not builder(bad), 'a version 6 plan needs its track')
    -- A shaped write that does not match the path (a stair where the path wants a full block) is refused.
    local shaped = copy(plan)
    for _, w in ipairs(shaped.writes) do
        if w.kind == 'road' and not w.name then w.name = materials.default.stair; w.param2 = 0; break end
    end
    local on_track = false
    for _, w in ipairs(shaped.writes) do
        for _, c in ipairs(shaped.track.path) do if c.x == w.x and c.z == w.z and w.name == materials.default.stair then on_track = true end end
    end
    if on_track then assert(not builder(shaped), 'a wrong shape on the track is refused') end
    local other = copy(plan); other.version = 5
    assert(not builder(other), 'a track is not a bridge')
end)

test('a track that ends where no road can resume is not built', function()
    local h = fixture.harness({track = true})
    local id = h.adopted()
    local endpoint = h.road(id).endpoint
    world(h, endpoint, RIDGE)
    fail_ordinary(h)
    h.column_override = function(x) if x > endpoint.x + 16 then return {status = 'water', reason = 'water'} end end
    local written = h.writes
    local ok = h.run_cycle(id)
    local road = h.road(id)
    assert(ok and h.builds == 0 and h.writes == written, 'nothing is built')
    assert(road.state == 'stopped' or road.state == 'open', road.state)
    local a = road.attempts[#road.attempts]
    local seen
    for _, t in ipairs(a.targets) do if t.kind == 'track' then seen = t end end
    assert(seen and seen.outcome ~= 'composed' and seen.expansions <= 12000, 'the track search ran and gave up within its allowance')
    assert(road.endpoint.x == endpoint.x)
end)

test('a track with no fallback survey or no tracks wired is skipped', function()
    local h = fixture.harness()   -- tracks not wired
    local id = h.adopted()
    local endpoint = h.road(id).endpoint
    world(h, endpoint, RIDGE)
    fail_ordinary(h)
    assert(h.run_cycle(id))
    local a = h.road(id).attempts[#h.road(id).attempts]
    for _, t in ipairs(a.targets) do assert(t.kind ~= 'track') end
    assert(a.track and not a.track.ran and a.track.reason == 'tracks unavailable')
end)

-- Footbridges (#179). The ground is level at y = 0; a canyon of the given width starts 6 nodes ahead of the road
-- end, cut 8 deep with sheer walls (or filled with water to y = -1), so only a plank deck gets across.
local function canyon(h, endpoint, width, water)
    for dx = 6, 5 + width do
        for z = -48, 48 do
            for y = -7, 0 do
                h.set(endpoint.x + dx, y, z, water and y < 0 and {name = 'mcl_core:water_source', param2 = 0} or {name = 'air', param2 = 0})
            end
        end
    end
    h.canyon = function(x) return x >= endpoint.x + 6 and x <= endpoint.x + 5 + width end
    if water then h.column_override = function(x) if h.canyon(x) then return {status = 'water', reason = 'water'} end end end
end
local function footbridge(width, water, h)
    h = h or fixture.harness({track = true})
    local id = h.adopted()
    local endpoint = h.road(id).endpoint
    canyon(h, endpoint, width, water)
    fail_ordinary(h)
    local plan
    h.compose_override = function(p) plan = copy(p); return p end
    return h, id, endpoint, function() assert(h.run_cycle(id)); return plan end
end
-- Every cell of a built track, the old road end and the far road, by column; planks stand for full blocks.
local function track_cells(h, record)
    local cells = {}
    local function add(p, plank)
        local n = node(h, p)
        if plank then assert(n.name == 'mcl_core:wood' and n.param2 == 0, 'plank at '..p.x..','..p.y..','..p.z..': '..n.name) end
        cells[p.x..':'..p.z] = {x = p.x, y = p.y, z = p.z, name = plank and materials.default.full or n.name, param2 = n.param2}
    end
    for _, p in ipairs(record.start_seam.surfaces) do add(p) end
    for i = 1, #record.track.far.headings do
        for _, p in ipairs(raster.segment(record.track.far.centerline[i], record.track.far.centerline[i + 1]).columns) do add(p) end
    end
    for _, p in ipairs(record.track.path) do add(p, p.deck) end
    return cells
end
local function assert_footbridge(h, id, plan, width, below)
    local road = h.road(id)
    assert(road.state == 'open', road.state..' '..tostring(road.stop and road.stop.reason))
    local record = h.growth_store:load_record(road.last_segment_id)
    assert(plan.version == 6 and h.builds == 1)
    local decks = {}
    for _, p in ipairs(record.track.path) do if p.deck then decks[#decks + 1] = p end end
    assert(#decks == width, 'deck nodes '..#decks)
    -- A straight level run of planks, flush with the cells either side, over what was there (nothing is written below).
    local extra = {}
    for _, p in ipairs(record.footprint.extra) do extra[p.x..':'..p.z] = true end
    for i, p in ipairs(decks) do
        assert(p.y == 0 and p.z == decks[1].z and p.x == decks[1].x + i - 1, 'a straight level deck')
        assert(node(h, p).name == 'mcl_core:wood', 'plank')
        assert(node(h, {x = p.x, y = -1, z = p.z}).name == below, 'nothing is written under the deck')
        for dy = 1, 3 do assert(node(h, {x = p.x, y = dy, z = p.z}).name == 'air', 'headroom') end
        assert(extra[p.x..':'..p.z], 'the deck is part of the footprint other roads avoid')
    end
    -- Walkable both ways between every pair of neighbouring cells, planks being level with the banks.
    local cells = track_cells(h, record)
    for _, c in pairs(cells) do
        for _, d in ipairs({{1, 0}, {0, 1}}) do
            local n = cells[(c.x + d[1])..':'..(c.z + d[2])]
            if n then assert(walk.step(c, n) and walk.step(n, c), 'a jump at '..c.x..','..c.y..','..c.z) end
        end
    end
    -- Inspect covers the planks and their headroom.
    local report = assert(h.growth:inspect(id, 'admin'))
    assert(report.world.status == 'matches_intended' and report.world.bridge and report.world.bridge.matches, report.world.status)
    assert(#record.verification == 4 * width and record.seam_status == 'verified')
    local a = road.attempts[#road.attempts]
    assert(a.track.deck == width, 'status carries the deck length')
    assert(dofile('src/commands.lua').growth_summary(h.growth:status(id)):find('footbridge'))
    return record, decks
end

for _, case in ipairs({{12, false, 'air'}, {32, false, 'air'}, {20, true, 'mcl_core:water_source'}}) do
    test('a track crosses a '..case[1]..'-node '..(case[2] and 'water' or 'canyon')..' on a plank footbridge and the road grows on', function()
        local h, id, endpoint, run = footbridge(case[1], case[2])
        local plan = run()
        local record, decks = assert_footbridge(h, id, plan, case[1], case[3])
        assert(decks[1].x == endpoint.x + 6 and h.road(id).endpoint.x > decks[#decks].x)
        -- A plank taken away is a mismatch inspection reports and never repairs.
        local p = decks[2]
        h.set(p.x, 0, p.z, {name = 'air', param2 = 0})
        assert(assert(h.growth:inspect(id, 'admin')).world.status == 'mismatch')
        assert(node(h, p).name == 'air')
        h.set(p.x, 0, p.z, {name = 'mcl_core:wood', param2 = 0})
        -- A restart keeps the record: inspection still matches and the next cycle grows from the far road.
        local road = h.road(id)
        h.restart()
        assert(assert(h.growth:inspect(id, 'admin')).world.status == 'matches_intended')
        local from = copy(road.endpoint)
        h.planner_wrap, h.compose_override = nil, nil
        local canyon_override = h.column_override
        h.column_override = function(x, z) if x > from.x + 40 then return nil end return canyon_override and canyon_override(x, z) end
        assert(h.run_cycle(id))
        local after = h.road(id)
        assert(after.state == 'open' and after.revision > road.revision and h.builds == 2, tostring(after.stop and after.stop.reason))
    end)
end

test('a footbridge that is too wide is not built', function()
    local h, id, endpoint = footbridge(33, false)
    h.run_cycle(id)
    local road = h.road(id)
    assert(h.builds == 0 and road.endpoint.x == endpoint.x, 'nothing is built')
    for dx = 6, 38 do assert(node(h, {x = endpoint.x + dx, y = 0, z = 0}).name == 'air') end
end)

test('a deck over protected, overgrown or unreadable nodes is not built', function()
    -- Protected plank: the access reports protection at one deck node.
    local h, id, endpoint = footbridge(12, false)
    local protect = h.access.is_protected
    h.access.is_protected = function(p, owner) if p.x == endpoint.x + 10 and p.y >= -2 and p.y <= 5 then return true end return protect(p, owner) end
    h.run_cycle(id)
    assert(h.builds == 0 and h.road(id).endpoint.x == endpoint.x, 'a protected deck node blocks every deck')
    -- Treetops across the canyon (the survey looks through them, the deck's own reads do not).
    local h2, id2, endpoint2 = footbridge(12, false)
    for y = -2, 4 do for z = -48, 48 do h2.set(endpoint2.x + 10, y, z, {name = 'mcl_core:leaves', param2 = 0}) end end
    h2.run_cycle(id2)
    assert(h2.builds == 0 and h2.road(id2).endpoint.x == endpoint2.x, 'leaves across the deck block it')
    -- Nodes the survey cannot read: no footbridge.
    local h3, id3, endpoint3 = footbridge(12, false)
    local get = h3.access.get_node
    h3.access.get_node = function(p) if p.y >= -2 and p.y <= 5 and p.x > endpoint3.x + 5 and p.x < endpoint3.x + 18 and not h3.in_survey then return nil end return get(p) end
    h3.run_cycle(id3)
    assert(h3.builds == 0, 'unreadable deck nodes: no footbridge')
end)

test('deck nodes are read through loaded mapblocks only', function()
    -- The deck's nodes lie beyond the survey's band: their tiles of the survey area are loaded first (existing
    -- blocks only), and a tile that cannot be loaded leaves its nodes unread, so no deck is planned there.
    local function tiles(fail)
        local h, id, endpoint = footbridge(12, false)
        local loaded = {}
        h.load_area = function(a, b)
            if b.y - a.y > 20 then loaded[#loaded + 1] = {x = a.x, z = a.z}; if fail then return false end end
        end
        h.run_cycle(id)
        return h, id, endpoint, loaded
    end
    local h, id, _, loaded = tiles(false)
    assert(h.builds == 1 and #loaded > 0 and #loaded < 40, 'tiles loaded '..#loaded)
    for _, t in ipairs(loaded) do assert(t.x % 16 == 0 and t.z % 16 == 0, 'whole mapblock columns') end
    local failed, id2, endpoint = tiles(true)
    assert(failed.builds == 0 and failed.road(id2).endpoint.x == endpoint.x, 'no deck without its nodes')
    assert(failed.road(id2).state == 'stopped' or failed.road(id2).state == 'open')
end)

test('the builder rejects a tampered footbridge and writes nothing', function()
    local h, _, _, run = footbridge(12, false)
    local plan = run()
    local function builder(p)
        return build.new(p, {now = function() return 0 end, after = function() end, load = function() end, access = h.access,
            classify = surface.classify, has_timer = function() return false end, write = function() error('no write expected') end,
            guard = function() return 'ok' end}, function() end)
    end
    assert(builder(plan), 'the untouched plan is accepted')
    local function tampered(edit, message)
        local p = copy(plan); edit(p); p.request.track = copy(p.track)
        local started, err = builder(p)
        assert(not started and err and err.code == 'build_failed', message)
    end
    local function deck_index() for i, c in ipairs(plan.track.path) do if c.deck then return i end end end
    local first = deck_index()
    tampered(function(p) p.track.path[first].deck = 'planks' end, 'deck is only ever true')
    tampered(function(p) p.track.path[first + 3].y = p.track.path[first + 3].y + 1 end, 'a step inside the deck')
    tampered(function(p) p.track.path[first].deck = nil end, 'a plank without its mark is a wrong shape')
    tampered(function(p) for i, c in ipairs(p.track.path) do if c.deck then c.deck = nil end end end, 'planks written where the path has road')
    tampered(function(p)
        for _, w in ipairs(p.writes) do if w.kind == 'deck' then w.material = 'mcl_core:cobble' end end
    end, 'a plank must be the deck material')
    tampered(function(p)
        for _, w in ipairs(p.writes) do if w.kind == 'deck' then w.kind = 'road'; w.material = nil; break end end
    end, 'a road write on the deck')
    local other = copy(plan)
    for _, c in ipairs(other.track.path) do c.deck = nil end
    other.request.track = copy(other.track)
    assert(not builder(other), 'plank writes are only for deck cells')
    -- Interrupted halfway, the build leaves a stopped road, which a restart and a retry recover.
end)

test('a footbridge build interrupted halfway is reported, never replayed, and a stopped cycle can be retried', function()
    local h, id, endpoint = footbridge(12, false)
    local seen = 0
    h.write_hook = function(p, n) if n.name == 'mcl_core:wood' then seen = seen + 1; if seen == 4 then error('the engine stopped') end end end
    assert(h.run_cycle(id))
    assert(h.road(id).state ~= 'open', 'an interrupted build is not a published road')
    h.restart()
    local report = assert(h.growth:inspect(id, 'admin'))
    assert(report.world.status == 'mismatch', 'the half-built deck does not match: '..tostring(report.world.status))
    assert(not h.growth:retry(id, 'admin'), 'a partial build is never replayed')
    -- A cycle that stopped before the build (here a failed survey) is retried into a footbridge.
    local h2, id2 = footbridge(12, false)
    h2.survey_error = {code = 'survey_failed', reason = 'scripted stop'}
    assert(h2.run_cycle(id2))
    assert(h2.road(id2).state == 'stopped')
    h2.restart()
    h2.survey_error = nil
    local sid, rerr = h2.growth:retry(id2, 'admin')
    assert(sid, rerr and (rerr.code..': '..tostring(rerr.reason)))
    h2.run_until(function() return h2.growth.active == nil end)
    local road = h2.road(id2)
    assert(road.state == 'open' and road.last_segment_id == sid, tostring(road.state)..' '..tostring(road.stop and road.stop.reason))
    local decks = 0
    for _, p in ipairs(h2.growth_store:load_record(sid).track.path) do if p.deck then decks = decks + 1 end end
    assert(decks == 12, 'the retry built the footbridge: '..decks)
    assert(assert(h2.growth:inspect(id2, 'admin')).world.status == 'matches_intended')
end)

print('ok - '..count..' growth track tests')
