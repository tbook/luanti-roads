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

print('ok - '..count..' growth track tests')
