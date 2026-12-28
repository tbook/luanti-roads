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
        local resolver = departures.new_resolver({access = h.access, surface = surface, ground = ground, owner = 'country_roads:outward'})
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
        local started, err = w.svc:start({settlement_id = departures.settlement_id(record.id), exit_id = letter, requester = 'country_roads:village',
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
    local resolver = departures.new_resolver({access = h.access, surface = surface, ground = ground, owner = 'country_roads:outward'})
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

test('tall grass above the start is accepted, blocks are loaded first, and rejections are logged', function()
    local w = world(); local h = w.h
    local adapter = departures.new_adapter({villages = w.villages})
    local descriptor = assert(adapter:exit(assert(adapter:settlement('village:v1:0,0,0')), 'E'))
    local terrain = {bounds = {min_x = -80, max_x = 120, min_z = -40, max_z = 40}, get_column = function(x, z)
        return {status = 'ok', ground_y = 0, material = 'mcl_core:stone', band = {[1] = {kind = 'natural', material = 'mcl_core:stone', protected = false}}}
    end}
    local loaded, logs, grass = 0, {}, true
    local access = {get_node = function(p)
        if grass and p.y == 1 then return {name = 'mcl_flowers:tallgrass', param2 = 0} end
        return h.access.get_node(p)
    end, is_protected = h.access.is_protected}
    local resolver = departures.new_resolver({access = access, surface = surface, ground = ground, owner = 'country_roads:outward',
        load_area = function() loaded = loaded + 1 end, log = function(l, m) logs[#logs + 1] = m end})
    assert(assert(resolver(terrain, descriptor, {x = 81, z = 0})).start.resolved.x == 17 and loaded >= 1)
    -- A node that is not loaded is named in the log.
    local unloaded = departures.new_resolver({access = {get_node = function() return nil end, is_protected = h.access.is_protected},
        surface = surface, ground = ground, owner = 'x', log = function(l, m) logs[#logs + 1] = m end})
    local none, why = unloaded(terrain, descriptor, {x = 81, z = 0})
    assert(not none and why.code == 'blocked_departure' and logs[#logs]:find('not loaded'), logs[#logs])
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
        owner = 'country_roads:growth', slots = slots})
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
    assert(w.svc:start({settlement_id = 'village:v1:0,0,0', exit_id = 'E', requester = 'country_roads:village',
        policy = {version = 1, assigned = {x = 1, z = 0}}, candidates = {{x = 81, z = 0}}}))
    h.run_until(function() return w.svc.active and w.svc.active.stage == 'building' end)
    assert(slots('v1:0,0,0') == 1)
    h.build_script = nil
    h.restart(); w.service()
    local served = assert(w.svc:served('village:v1:0,0,0'))
    assert(served.E and served.E.status == 'uncertain')
    assert(assert(slots('v1:0,0,0')) == 1)
end)

------------------------------------------------------------- automatic step
local auto_module = dofile('src/village_departures_auto.lua')
local outward_fixture = dofile('tests/outward_fixture.lua')
local function auto_for(w, options)
    options = options or {}
    local clock = {t = 100}
    local proxy = setmetatable({}, {__index = function(_, name)
        return function(_, ...)
            if name == 'start' and options.on_start then options.on_start() end
            return w.svc[name](w.svc, ...)
        end
    end})
    local logs = {}
    local a, e = auto_module.new({enabled = options.enabled ~= false, now = function() return clock.t end, storage = options.storage or w.h.storage,
        serialize = outward_fixture.serialize, deserialize = outward_fixture.deserialize,
        connected = function() return options.players or {'alice'} end,
        sample = function() return options.position or {x = 5.4, y = 1, z = 3.2} end,
        villages = options.villages or w.villages, service = options.service or proxy, slots = slots_of(w),
        slot_busy = function() return w.h.jobs.active ~= nil end, departures = departures,
        axis_override = options.axis_override,
        log = function(level, message) logs[#logs + 1] = level .. ': ' .. message end})
    assert(a, e and e.reason)
    local self = {auto = a, clock = clock, logs = logs}
    function self.run(seconds)
        for _ = 1, seconds do
            clock.t = clock.t + 1
            a:step()
            w.h.run()
        end
    end
    return self
end
local function doc_of(w) return outward_fixture.deserialize(w.h.storage.data['village_departures/v1']) end
local function side_letters(w)
    local letters = {}
    for letter, side in pairs(doc_of(w).villages['v1:0,0,0'].sides) do letters[#letters + 1] = letter .. ':' .. tostring(side.outcome) end
    table.sort(letters); return table.concat(letters, ',')
end

test('a nearby player starts both sides once; repeats and restarts add nothing', function()
    local w = world(); local a = auto_for(w)
    a.run(40)
    local axis = departures.axis_for('v1:0,0,0')
    local expected = axis == 'EW' and 'E:built,W:built' or 'N:built,S:built'
    assert(side_letters(w) == expected, side_letters(w))
    local served = assert(w.svc:served('village:v1:0,0,0'))
    local n = 0; for _ in pairs(served) do n = n + 1 end
    assert(n == 2)
    w.h.builds = 0
    a.run(700)                       -- repeated activation: settled, nothing new
    assert(w.h.builds == 0)
    -- Restart: new stores, new services, new automatic step over the saved document.
    w.h.restart(); w.service()
    local again = auto_for(w)
    again.run(40)
    assert(w.h.builds == 0 and side_letters(w) == expected)
    -- Every started side left an adoptable verified seed.
    for _, entry in pairs(served) do
        local op = assert(w.h.outward:operation(entry.op_id))
        assert(op.growth and op.growth.state == 'verified')
    end
end)

test('exploration drives activation: far players, no players and disabled start nothing', function()
    local w = world()
    auto_for(w, {position = {x = 200, y = 1, z = 0}}).run(30)
    auto_for(w, {players = {}}).run(30)
    auto_for(w, {enabled = false}).run(30)
    assert(w.h.builds == 0 and w.h.storage.data['village_departures/v1'] == nil)
    auto_for(w, {position = {x = 40, y = 1, z = 0}}).run(30)   -- 40 nodes: inside 48
    assert(w.h.builds >= 1)
end)

test('an incoming road on one side leaves a single departure on the opposite side', function()
    local w = world(); add_claim(w, 12)   -- arrival on the east
    local a = auto_for(w); a.run(60)
    assert(side_letters(w) == 'W:built', side_letters(w))
    local w2 = world()
    assert(w2.h.growth_store:update(function(d)
        d.claims['village:v1:0,0,0/arrival:0:1:-12'] = {kind = 'village_arrival', road_id = 'incoming', state = 'pending'}; return true
    end))
    auto_for(w2).run(60)
    assert(side_letters(w2) == 'N:built', side_letters(w2))
    -- Two incoming roads fill the village: no departure at all.
    local w3 = world(); add_claim(w3, 12); add_claim(w3, -12)
    auto_for(w3).run(60)
    assert(w3.h.builds == 0 and w3.h.storage.data['village_departures/v1'] == nil)
end)

test('the attempt is saved before the service starts and a saved attempt is never repeated', function()
    local w = world()
    local seen
    local a = auto_for(w, {on_start = function()
        local saved = doc_of(w).villages['v1:0,0,0']
        local count = 0; for _, side in pairs(saved.sides) do count = count + side.attempts end
        seen = (seen or 0) + 1
        assert(count == seen, 'attempt ' .. seen .. ' not saved before start; saved ' .. count)
    end})
    a.run(40)
    assert(seen == 2)
    -- A crash between the save and the start: the document has the attempt, no operation exists.
    local crashed = world()
    local saved_doc = {schema = 1, villages = {['v1:0,0,0'] = {axis = 'EW', sides = {E = {attempts = 1}, W = {attempts = 1}}}}}
    crashed.h.storage.data['village_departures/v1'] = outward_fixture.serialize(saved_doc)
    auto_for(crashed).run(40)
    assert(crashed.h.builds == 0 and crashed.h.surveys == 0)
    -- A save that fails starts nothing.
    local failing = world()
    failing.h.storage.fail_set = function(key) return key == 'village_departures/v1' end
    auto_for(failing).run(40)
    assert(failing.h.builds == 0 and failing.h.surveys == 0)
end)

test('a blocked departure is reported once with its reason and not retried', function()
    local w = world()
    local plan = departures.plan_sides(w.record, nil, {})
    local first = plan.sides[1]
    local start = departures.start_point(w.record, first)
    local d = departures.DIRS[first]
    for _, step in ipairs({0, 4, 8}) do w.h.set(start.x + d.x * step, 0, start.z + d.z * step, {name = 'mcl_core:water_source', param2 = 0}) end
    local a = auto_for(w); a.run(40)
    local saved = doc_of(w).villages['v1:0,0,0'].sides[first]
    assert(saved.outcome == 'failed' and saved.code == 'blocked_departure' and saved.reason:find('edge of village'), tostring(saved.reason))
    local surveys = w.h.surveys
    a.run(900)
    assert(w.h.surveys == surveys, 'a blocked side must not be retried')
    local status = a.auto:status('v1:0,0,0')
    assert(status.village.sides[first].code == 'blocked_departure' and status.used >= 0)
    -- The other side still departed.
    assert(side_letters(w):find(departures.OPPOSITE[first] .. ':built'))
end)

test('a side that failed only because of a possible town site is given back and tried again later', function()
    local w = world()
    local starts, finish = {}, nil
    local scripted = {}
    function scripted:start(request)
        starts[#starts + 1] = request
        finish = request.on_done
        return {op_id = 'scripted-'..#starts, state = 'planning'}
    end
    function scripted:status() return nil end
    function scripted:served(id) return w.svc:served(id) end
    local a = auto_for(w, {service = scripted})
    a.run(5)
    assert(#starts == 1, 'one side started')
    local letter = starts[1].exit_id
    assert(doc_of(w).villages['v1:0,0,0'].sides[letter].attempts == 1)
    finish({state = 'failed', error = {code = 'bounded_no_route', reason = 'x', hold = {'cand-2'}}})
    local saved = doc_of(w).villages['v1:0,0,0']
    assert(not saved or not saved.sides[letter], 'the attempt was given back')
    assert(table.concat(a.logs, '|'):find('cand-2', 1, true), 'the candidate is named')
    a.run(20)
    assert(#starts == 1, 'it waits before another try')
    a.run(40)
    assert(#starts >= 2 and starts[2].exit_id == letter, 'the same side was tried again')
    -- An ordinary failure still consumes the attempt.
    finish({state = 'failed', error = {code = 'bounded_no_route', reason = 'x'}})
    assert(doc_of(w).villages['v1:0,0,0'].sides[letter].outcome == 'failed')
end)

test('absent Living Villages and an unreadable document are quiet and non-destructive', function()
    local w = world()
    local none = village_adapter.new(function() return nil end)
    auto_for(w, {villages = none}).run(40)
    assert(w.h.builds == 0 and w.h.surveys == 0)
    local broken = world()
    broken.h.storage.data['village_departures/v1'] = 'garbage'
    local a = auto_for(broken); a.run(40)
    assert(a.auto:status().unreadable and broken.h.builds == 0)
    assert(broken.h.storage.data['village_departures/v1'] == 'garbage')
    local future = world()
    future.h.storage.data['village_departures/v1'] = outward_fixture.serialize({schema = 2, villages = {}})
    assert(auto_for(future).auto:status().unreadable)
end)

test('/roads_village shows every side, its outcome and blocked reasons', function()
    local commands = dofile('src/commands.lua')
    local w = world()
    local first = departures.plan_sides(w.record, nil, {}).sides[1]
    local start, d = departures.start_point(w.record, first), departures.DIRS[first]
    for _, step in ipairs({0, 4, 8}) do w.h.set(start.x + d.x * step, 0, start.z + d.z * step, {name = 'mcl_core:water_source', param2 = 0}) end
    local a = auto_for(w); a.run(40)
    local registered = {}
    local engine = {register_chatcommand = function(name, def) registered[name] = def end, get_player_by_name = function() end}
    assert(commands.register(engine, w.h.jobs, surface, nil, nil, nil, {auto = a.auto}))
    local def = assert(registered.roads_village)
    assert(def.privs.server and def.description:find('roads_village_departures', 1, true))
    local ok, text = def.func('admin', '')
    assert(ok and text:find('enabled', 1, true) and text:find('blocked_departure', 1, true) and text:find('built', 1, true), text)
    ok, text = def.func('admin', 'status v1:0,0,0')
    assert(ok and text:find('Roads using this village: 1 of 2', 1, true) and text:find('edge of village', 1, true), text)
    ok, text = def.func('admin', 'status nowhere')
    assert(ok and text:find('no departure has been started', 1, true))
    assert(not def.func('admin', 'bogus'))
    assert(not commands.register(engine, w.h.jobs, surface, nil, nil, nil, {}))
end)

test('an arrival lands on the side facing the incoming road and avoids a departure side', function()
    local function arrival_side(w, from, with_slots)
        local dest = village_destinations.new({villages = w.villages, access = w.h.access, surface = surface, ground = ground,
            owner = 'country_roads:growth', slots = with_slots and slots_of(w) or nil})
        local item = assert(dest.providers.village:nearby(from, 200, 10)).items[1]
        local attachment = assert(dest.attachments.village:resolve(item, {mode = 'final', road_id = 'r'}))
        local terrain = {bounds = {min_x = -120, max_x = 120, min_z = -120, max_z = 120}, get_column = function(x, z)
            if math.abs(x) > 120 or math.abs(z) > 120 then return {status = 'outside'} end
            return {status = 'ok', ground_y = 0, material = 'mcl_core:stone', band = {[1] = {kind = 'natural', material = 'mcl_core:stone', protected = false}}}
        end}
        local result = assert(attachment:endpoint(terrain, {start = {x = from.x, y = 0, z = from.z}}))
        local p = result.goal.resolved
        if math.abs(p.x) >= math.abs(p.z) then return p.x >= 0 and 'E' or 'W' end
        return p.z >= 0 and 'N' or 'S'
    end
    local w = world()
    assert(arrival_side(w, {x = 80, y = 0, z = 0}) == 'E')
    assert(arrival_side(w, {x = -80, y = 0, z = 0}) == 'W')
    assert(arrival_side(w, {x = 0, y = 0, z = 80}) == 'N')
    assert(arrival_side(w, {x = 0, y = 0, z = -80}) == 'S')
    -- With an east departure in place, an arrival from the east takes another side.
    assert(assert(w.depart('E')).state == 'built')
    assert(arrival_side(w, {x = 80, y = 0, z = 0}, true) ~= 'E')
    assert(arrival_side(w, {x = -80, y = 0, z = 0}, true) == 'W')
end)

------------------------------------------------------------- axis override (#229)
test('the perpendicular axis of a heading is cardinal and deterministic', function()
    local p = departures.perpendicular_axis
    assert(p({x = 1, z = 0}) == 'NS' and p({x = -1, z = 0}) == 'NS')
    assert(p({x = 0, z = 1}) == 'EW' and p({x = 0, z = -1}) == 'EW')
    assert(p({x = 2, z = 1}) == 'NS' and p({x = 1, z = 3}) == 'EW')
    assert(p({x = 1, z = 1}) == 'NS' and p({x = 1, z = -1}) == 'NS' and p({x = -1, z = 1}) == 'NS')
    assert(p({x = 0, z = 0}) == nil and p(nil) == nil and p({x = 'a', z = 0}) == nil)
end)

test('an axis override is used instead of the id axis and survives a restart', function()
    local w = world()
    local other = departures.axis_for('v1:0,0,0') == 'EW' and 'NS' or 'EW'
    local a = auto_for(w)
    assert(a.auto:set_axis('v1:0,0,0', other) == true)
    a.run(40)
    local expected = other == 'EW' and 'E:built,W:built' or 'N:built,S:built'
    assert(side_letters(w) == expected, side_letters(w))
    assert(doc_of(w).villages['v1:0,0,0'].axis == other)
    -- Restart with the override saved but nothing started yet: the same axis is used.
    local v = world()
    assert(auto_for(v).auto:set_axis('v1:0,0,0', other) == true)
    v.h.restart(); v.service()
    auto_for(v).run(40)
    assert(side_letters(v) == expected, side_letters(v))
end)

test('an override is ignored once the village axis is recorded', function()
    local w = world()
    local recorded = departures.axis_for('v1:0,0,0')
    local other = recorded == 'EW' and 'NS' or 'EW'
    local first = recorded == 'EW' and 'E' or 'N'
    w.h.storage.data['village_departures/v1'] = outward_fixture.serialize({schema = 1, villages = {
        ['v1:0,0,0'] = {axis = recorded, override = other, sides = {[first] = {attempts = 1, outcome = 'built'}}}}})
    auto_for(w).run(40)
    local expected_opposite = departures.OPPOSITE[first]
    assert(side_letters(w) == first .. ':built,' .. expected_opposite .. ':built', side_letters(w))
    assert(doc_of(w).villages['v1:0,0,0'].axis == recorded)
end)

test('an invalid axis or village id is rejected and nothing is stored', function()
    local w = world()
    local a = auto_for(w)
    local ok, e = a.auto:set_axis('v1:0,0,0', 'XY')
    assert(ok == nil and e.code == 'invalid_axis')
    ok, e = a.auto:set_axis('v1:0,0,0', 'E')
    assert(ok == nil and e.code == 'invalid_axis')
    ok, e = a.auto:set_axis('', 'NS')
    assert(ok == nil and e.code == 'invalid_village')
    ok, e = a.auto:set_axis('a/b', 'NS')
    assert(ok == nil and e.code == 'invalid_village')
    assert(w.h.storage.data['village_departures/v1'] == nil)
    -- A bad stored override makes the document unreadable, like any other bad document.
    local bad = world()
    bad.h.storage.data['village_departures/v1'] = outward_fixture.serialize({schema = 1, villages = {['v1:0,0,0'] = {override = 'XY', sides = {}}}})
    assert(auto_for(bad).auto:status().unreadable)
end)

test('a failed save leaves no override behind', function()
    local w = world()
    w.h.storage.fail_set = function(key) return key == 'village_departures/v1' end
    local a = auto_for(w)
    local ok, e = a.auto:set_axis('v1:0,0,0', 'NS')
    assert(ok == nil and e.code == 'storage_failed')
    w.h.storage.fail_set = nil
    a.run(40)
    assert(side_letters(w) == (departures.axis_for('v1:0,0,0') == 'EW' and 'E:built,W:built' or 'N:built,S:built'))
end)

------------------------------------------------------- spawn axis lookup (#227)
test('the spawn lookup axis is used and saved when no axis is saved yet', function()
    local w = world()
    local other = departures.axis_for('v1:0,0,0') == 'EW' and 'NS' or 'EW'
    local seen
    local a = auto_for(w, {axis_override = function(record) seen = record; return other end})
    a.run(40)
    local expected = other == 'EW' and 'E:built,W:built' or 'N:built,S:built'
    assert(side_letters(w) == expected, side_letters(w))
    assert(doc_of(w).villages['v1:0,0,0'].axis == other and seen.id == 'v1:0,0,0')
end)

test('the spawn lookup is ignored once an axis is saved, and a bad answer falls back', function()
    local w = world()
    local recorded = departures.axis_for('v1:0,0,0')
    local other = recorded == 'EW' and 'NS' or 'EW'
    local first = recorded == 'EW' and 'E' or 'N'
    w.h.storage.data['village_departures/v1'] = outward_fixture.serialize({schema = 1, villages = {
        ['v1:0,0,0'] = {axis = recorded, sides = {[first] = {attempts = 1, outcome = 'built'}}}}})
    auto_for(w, {axis_override = function() return other end}).run(40)
    assert(doc_of(w).villages['v1:0,0,0'].axis == recorded)
    local v = world()
    auto_for(v, {axis_override = function() return 'XY' end}).run(40)
    assert(doc_of(v).villages['v1:0,0,0'].axis == recorded)
    local x = world()
    auto_for(x, {axis_override = function() error('boom') end}).run(40)
    assert(doc_of(x).villages['v1:0,0,0'].axis == recorded)
end)

-- Village departures use the seeded target rule (#242): leaves above the target
-- do not reject it. The start still follows the ordinary rule and is found by
-- ops.ground.clear, which is unchanged.
test('a village departure target under leaves resolves, and the player-style endpoint still rejects it', function()
    local w = world(); local h = w.h
    local adapter = departures.new_adapter({villages = w.villages})
    local descriptor = assert(adapter:exit(assert(adapter:settlement('village:v1:0,0,0')), 'E'))
    local terrain = {bounds = {min_x = -80, max_x = 120, min_z = -40, max_z = 40}, get_column = function(x, z)
        if x < -80 or x > 120 or z < -40 or z > 40 then return {status = 'outside'} end
        local above = (x == 81 and z == 0) and {kind = 'replaceable', material = 'mcl_core:leaves'}
            or {kind = 'natural', material = 'mcl_core:stone', protected = false}
        return {status = 'ok', ground_y = 0, material = 'mcl_core:stone', band = {[1] = above}}
    end}
    local resolver = departures.new_resolver({access = h.access, surface = surface, ground = ground, owner = 'country_roads:outward'})
    local ok = assert(resolver(terrain, descriptor, {x = 81, z = 0}))
    assert(ok.goal.resolved.x == 81 and ok.start.resolved.x == 17)
    local first = {x = 17, y = 0.5, z = 0}
    assert(surface.endpoints(terrain, first, {x = 81, y = 0.5, z = 0}) == nil)
    assert(surface.endpoints(terrain, first, {x = 81, y = 0.5, z = 0}, true) ~= nil)
end)
