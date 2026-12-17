-- SPDX-License-Identifier: GPL-3.0-or-later
-- Village departures (#113): pure axis, start and slot rules, the Towns-shaped
-- adapter and endpoint resolver, and the real outward and growth services over a
-- simulated world.
local departures = dofile('src/village_departures.lua')
local village_adapter = dofile('src/village_adapter.lua')
local towns_adapter = dofile('src/towns_adapter.lua')
local outward = dofile('src/outward.lua')
local surface = dofile('src/surface.lua')
local ground = dofile('src/natural_ground.lua')
local fixture = dofile('tests/growth_fixture.lua')
local function test(name, fn) local ok, e = pcall(fn); if not ok then error('village departures ' .. name .. ': ' .. tostring(e)) end end
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local function box(x1, z1, x2, z2, name) return {name = name or 'house', bounds = {minp = {x = x1, y = -20, z = z1}, maxp = {x = x2, y = 30, z = z2}}} end
local function village(id)
    return {id = id or 'v1:0,0,0', revision = 1, bell = {x = 0, y = 1, z = 0},
        extent = {minp = {x = -24, y = -20, z = -24}, maxp = {x = 24, y = 30, z = 24}},
        buildings = {box(-4, -4, 4, 4, 'belltower'), box(8, -2, 14, 2), box(-6, 12, 2, 18), box(-2, -16, 2, -10)}}
end

test('axis is stable for an id and splits between both axes', function()
    assert(departures.axis_for('v1:0,0,0') == departures.axis_for('v1:0,0,0'))
    local seen = {}
    for i = 1, 20 do seen[departures.axis_for('v1:' .. i .. ',0,0')] = true end
    assert(seen.EW and seen.NS)
end)

test('incoming arrival takes one side so only the opposite side departs', function()
    local r = village()
    for _, case in ipairs({{'village:v1:0,0,0/arrival:12:1:0', 'W'}, {'village:v1:0,0,0/arrival:-12:1:1', 'E'},
        {'village:v1:0,0,0/arrival:1:1:12', 'S'}, {'village:v1:0,0,0/arrival:0:1:-12', 'N'}}) do
        local plan = departures.plan_sides(r, nil, {case[1]})
        assert(#plan.sides == 1 and plan.sides[1] == case[2], case[1] .. ' -> ' .. table.concat(plan.sides, ','))
    end
    local none = departures.plan_sides(r, nil, {})
    assert(#none.sides == 2 and none.sides[1] ~= none.sides[2])
    assert(departures.OPPOSITE[none.sides[1]] == none.sides[2])
    -- A persisted axis wins over the hash; two arrivals leave no side.
    local persisted = departures.plan_sides(r, 'NS', {})
    assert(persisted.axis == 'NS' and persisted.sides[1] == 'N' and persisted.sides[2] == 'S')
    local both = departures.plan_sides(r, nil, {'village:v1:0,0,0/arrival:12:1:0', 'village:v1:0,0,0/arrival:-12:1:0'})
    assert(#both.sides == 0)
end)

test('start lies beyond every building crossing the corridor and is clamped to the extent', function()
    local r = village()
    local e = departures.start_point(r, 'E'); assert(e.x == 17 and e.z == 0 and not e.clamped)  -- house reaches x=14
    local w = departures.start_point(r, 'W'); assert(w.x == -7 and w.z == 0)                      -- belltower only
    local n = departures.start_point(r, 'N'); assert(n.z == 21 and n.x == 0)                      -- building at z 12..18
    local s = departures.start_point(r, 'S'); assert(s.z == -19)
    r.buildings[#r.buildings + 1] = box(20, -1, 23, 1)   -- reaches 23 of an extent edge at 24
    local c = departures.start_point(r, 'E'); assert(c.clamped and c.x == 24 and c.far == 23)
    r.buildings[#r.buildings + 1] = box(20, -1, 24, 1)   -- touches the edge: still never inside
    c = departures.start_point(r, 'E'); assert(c.x == 25)
    for _, letter in ipairs({'N', 'E', 'S', 'W'}) do
        local p = departures.start_point(r, letter)
        for _, b in ipairs(r.buildings) do
            local q = b.bounds
            assert(not (p.x >= q.minp.x and p.x <= q.maxp.x and p.z >= q.minp.z and p.z <= q.maxp.z), letter .. ' start inside ' .. b.name)
        end
    end
    -- A building well off the corridor does not push the start out.
    local off = village(); off.buildings[#off.buildings + 1] = box(10, 6, 20, 9)
    assert(departures.start_point(off, 'E').x == 17)
end)

test('slot count adds reserving operations and live incoming claims', function()
    local used = departures.slots_used
    assert(used({}, {}) == 0)
    assert(used({E = {status = 'served'}}, {}) == 1)
    assert(used({E = {status = 'uncertain'}}, {{state = 'held'}}) == 2)
    assert(used({}, {{state = 'pending'}, {state = 'held'}}) == 2)
    assert(used({W = {}}, {{state = 'uncertain'}, {state = 'retired'}}) == 2)
    assert(used(nil, nil) == 0)
end)

-------------------------------------------------------------- engine world
local function world(options)
    local h = fixture.harness({aligned_bounds = true})
    local record = (options and options.record) or village()
    local api = {version = 1, get = function(id) if id == record.id then return record end end,
        nearby = function() return {records = {record}, truncated = false} end}
    local villages = village_adapter.new(function() return {villages = api} end)
    local w = {h = h, record = record, villages = villages, api = api}
    function w.service()
        local adapter = departures.new_adapter({villages = villages})
        local resolver = departures.new_resolver({access = h.access, surface = surface, ground = ground, owner = 'roads:outward'})
        local svc = assert(outward.new({jobs = h.jobs, towns = adapter, store = h.store, now = function() return h.time end, after = h.after,
            world_config = function() return h.config end, survey = h.survey, start_survey = h.start_survey,
            exit_endpoints = resolver, new_planner = h.new_planner, compose = h.compose, start_build = h.start_build,
            wrap_terrain = towns_adapter.wrap_terrain, save_interval = function() return 5.3 end,
            growth = h.growth.hooks, log = function() end}))
        w.svc = svc
        return svc
    end
    w.service()
    function w.depart(letter)
        local d = departures.DIRS[letter]
        local s = departures.start_point(record, letter)
        local targets = {}
        for _, n in ipairs(departures.TARGETS) do targets[#targets + 1] = {x = s.x + d.x * n, z = s.z + d.z * n} end
        local started, err = w.svc:start({settlement_id = departures.settlement_id(record.id), exit_id = letter, requester = 'roads:village',
            policy = {version = 1, assigned = {x = d.x, z = d.z}}, candidates = targets})
        if not started then return nil, err end
        h.run_until(function() return h.outward:status() == nil and w.svc:status() == nil end)
        return w.svc:status(departures.settlement_id(record.id))
    end
    return w
end

test('a departure builds a verified seed that growth adopts and extends', function()
    local w = world(); local h = w.h
    local status = assert(w.depart('E'))
    assert(status.state == 'built', status.state .. ' ' .. tostring(status.error and status.error.reason))
    assert(status.growth and status.growth.state == 'verified')
    local op = assert(h.outward:operation(status.op_id))
    assert(op.settlement_id == 'village:v1:0,0,0' and op.exit_id == 'E')
    local road_id = assert(h.growth:adopt(status.op_id, 'test'))
    assert(h.road(road_id).source.settlement_id == 'village:v1:0,0,0')
    assert(h.road(road_id).preferred.x == 1)
    -- Every write is outside the building footprints and beyond the nominal start.
    h.builds = 0
    assert(h.run_cycle(road_id))
    assert(h.builds >= 1)
    local x = h.road(road_id).endpoint.x
    assert(x > 17 + 40, 'growth should extend outward, endpoint x=' .. x)
    h.restart(); w.service()
    local again, err = w.depart('E')
    assert(not again and err.code == 'already_reserved')
end)

test('an obstructed start reports blocked_departure with zero writes', function()
    local w = world(); local h = w.h
    -- Water-like blockage: no natural floor within the three tried stations.
    for _, dx in ipairs({0, 4, 8}) do h.set(17 + dx, 0, 0, {name = 'mcl_core:water_source', param2 = 0}) end
    local status = assert(w.depart('E'))
    assert(status.state == 'failed' and status.writes == 'none', status.state)
    assert(status.error.code == 'blocked_departure', status.error.code)
    assert(status.error.reason:find('edge of village'), status.error.reason)
    assert(h.writes == 0 and h.builds == 0)
    -- Zero writes reserve nothing.
    assert(next(w.svc:served('village:v1:0,0,0')) == nil)
end)

test('the resolver skips stations inside a building and stays on natural ground', function()
    local w = world(); local h = w.h
    local adapter = departures.new_adapter({villages = w.villages})
    local descriptor = assert(adapter:exit(assert(adapter:settlement('village:v1:0,0,0')), 'E'))
    assert(descriptor.anchor.x == 17 and descriptor.direction.x == 1 and descriptor.settlement_id == 'village:v1:0,0,0')
    local resolver = departures.new_resolver({access = h.access, surface = surface, ground = ground, owner = 'roads:outward'})
    local terrain = {bounds = {min_x = -80, max_x = 120, min_z = -40, max_z = 40}, get_column = function(x, z)
        if x < -80 or x > 120 or z < -40 or z > 40 then return {status = 'outside'} end
        return {status = 'ok', ground_y = 0, material = 'mcl_core:stone', band = {[1] = {kind = 'natural', material = 'mcl_core:stone', protected = false}}}
    end}
    local ok = assert(resolver(terrain, descriptor, {x = 81, z = 0}))
    assert(ok.start.resolved.x == 17 and ok.goal.resolved.x == 81)
    descriptor.rects[#descriptor.rects + 1] = {x1 = 15, z1 = -3, x2 = 19, z2 = 3}
    assert(assert(resolver(terrain, descriptor, {x = 81, z = 0})).start.resolved.x == 21)
    descriptor.rects[#descriptor.rects + 1] = {x1 = 20, z1 = -3, x2 = 30, z2 = 3}
    local none, why = resolver(terrain, descriptor, {x = 81, z = 0})
    assert(not none and why.code == 'blocked_departure')
    -- A protected start is never used.
    local guarded = {get_node = h.access.get_node, is_protected = function() return true end}
    local blocked, bwhy = departures.new_resolver({access = guarded, surface = surface, ground = ground, owner = 'x'})(terrain,
        assert(adapter:exit(assert(adapter:settlement('village:v1:0,0,0')), 'E')), {x = 81, z = 0})
    assert(not blocked and bwhy.code == 'blocked_departure')
end)

test('the adapter fails closed and detects a changed record', function()
    local w = world()
    local adapter = departures.new_adapter({villages = w.villages})
    local s = assert(adapter:settlement('village:v1:0,0,0'))
    local d = assert(adapter:exit(s, 'W'))
    assert(adapter:recheck(d))
    w.record.revision = 2
    local ok, why = adapter:recheck(d)
    assert(not ok and why.code == 'stale_exit')
    assert(not adapter:settlement('towns:1'))
    assert(not adapter:exit(s, 'X'))
    assert(adapter:writer() == nil)
    assert(adapter:overlay({x1 = -50, z1 = -50, x2 = 50, z2 = 50})[1].x1 ~= nil)
    local guard = adapter:new_guard()
    assert(guard({writes = {{x = 100, y = 1, z = 100}}}) == 'ok')
    assert(guard({writes = {{x = 10, y = 1, z = 0}}}) == 'fail')
end)

----------------------------------------------------------- slot accounting
local village_destinations = dofile('src/village_destinations.lua')
local function slots_of(w)
    return departures.new_slots({served = function(sid) return w.svc:served(sid) end,
        claims = function(prefix, limit) return w.h.growth_store:claims_with_prefix(prefix, limit) end})
end
local function add_claim(w, x, state)
    assert(w.h.growth_store:update(function(d)
        d.claims['village:v1:0,0,0/arrival:' .. x .. ':1:0'] = {kind = 'village_arrival', road_id = 'incoming' .. x, state = state or 'held'}
        return true
    end))
end
local function destination_of(w, slots)
    local d = village_destinations.new({villages = w.villages, access = w.h.access, surface = surface, ground = ground,
        owner = 'roads:growth', slots = slots})
    return d
end

test('zero to two incoming roads and departures fill a village at two and no more', function()
    for departed = 0, 2 do
        local w = world(); local slots = slots_of(w)
        local dest = destination_of(w, slots)
        local d = {id = 'v1:0,0,0', approach_id = 'arrival:0:1:0'}
        if departed >= 1 then assert(assert(w.depart('E')).state == 'built') end
        if departed >= 2 then assert(assert(w.depart('W')).state == 'built') end
        for incoming = 0, 2 do
            if incoming > 0 then add_claim(w, incoming == 1 and 12 or -12) end
            local used = assert(slots('v1:0,0,0'))
            assert(used == departed + incoming, 'departed ' .. departed .. ' incoming ' .. incoming .. ' used ' .. used)
            local why = dest.unavailable(d)
            if used >= 2 then assert(why == 'village_full', tostring(why)) else assert(why == nil, tostring(why)) end
        end
    end
end)

test('released claims, zero-write failures and unreadable counts', function()
    local w = world(); local slots = slots_of(w)
    local dest = destination_of(w, slots)
    add_claim(w, 12, 'retired'); add_claim(w, -12, 'retired')
    assert(slots('v1:0,0,0') == 0)
    -- A failed departure that wrote nothing reserves nothing.
    for _, dx in ipairs({0, 4, 8}) do w.h.set(17 + dx, 0, 0, {name = 'mcl_core:water_source', param2 = 0}) end
    assert(assert(w.depart('E')).state == 'failed')
    assert(slots('v1:0,0,0') == 0)
    -- Without a lookup the cap is not applied; a broken lookup fails closed.
    assert(village_destinations.new({villages = w.villages, access = w.h.access, surface = surface, ground = ground,
        owner = 'x'}).unavailable({id = 'v1:0,0,0'}) == nil)
    local broken = destination_of(w, function() return nil, {code = 'unreadable'} end)
    assert(broken.unavailable({id = 'v1:0,0,0'}) == 'village_slots_unknown')
end)

test('an interrupted building departure still counts across a restart', function()
    local w = world(); local h = w.h
    local slots = slots_of(w)
    h.build_script = function() return {cancel = function() end} end   -- the builder never finishes
    assert(w.svc:start({settlement_id = 'village:v1:0,0,0', exit_id = 'E', requester = 'roads:village',
        policy = {version = 1, assigned = {x = 1, z = 0}}, candidates = {{x = 81, z = 0}}}))
    h.run_until(function() return w.svc.active and w.svc.active.stage == 'building' end)
    assert(slots('v1:0,0,0') == 1)
    h.build_script = nil
    h.restart(); w.service()
    local served = assert(w.svc:served('village:v1:0,0,0'))
    assert(served.E and served.E.status == 'uncertain')
    assert(assert(slots('v1:0,0,0')) == 1)
end)
