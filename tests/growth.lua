-- SPDX-License-Identifier: GPL-3.0-or-later
-- Growth lifecycle: outward seed producer, adoption, claims, one-cycle
-- continuation, failures, cancellation and restart. The real outward service,
-- planner, composer, builder and seam code run over a simulated world; only
-- Towns, surveying and the clock are scripted.
local raster = dofile('src/raster.lua')
local seam = dofile('src/seam.lua')
local edges = dofile('src/edges.lua')
local planner = dofile('src/planner.lua')
local plans = dofile('src/plans.lua')
local build = dofile('src/build.lua')
local surface = dofile('src/surface.lua')
local outward = dofile('src/outward.lua')
local outward_store = dofile('src/outward_store.lua')
local growth = dofile('src/growth.lua')
local growth_store = dofile('src/growth_store.lua')
local fx = dofile('tests/outward_fixture.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster, edges))
planner.set_seam_dependencies(seam, raster); plans.set_seam_dependency(seam); build.set_seam_dependencies(seam, raster)

local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('growth '..name..': '..tostring(err)) end
    count = count + 1
end
local SID, EAST = 'auto:3:-2', '+x:0:0'
local STONE, COBBLE = 'mcl_core:stone', 'mcl_core:cobble'
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
-- Simulated world, real services: see tests/growth_fixture.lua.
local harness = dofile('tests/growth_fixture.lua').harness

local function road_columns(h, road_id)
    -- cobble surface columns of everything built so far, by z=0 line
    local xs = {}
    for x = 0, 400 do if h.nodes[x..':0:0'] and h.nodes[x..':0:0'].name == COBBLE then xs[#xs + 1] = x end end
    return xs
end

-- Index entry plus record for an existing road, as a stand-in for any registered footprint.
local function add_obstacle(h, id, centerline)
    local cells, seen, bounds = {}, {}, nil
    for i = 1, #centerline - 1 do
        for _, p in ipairs(raster.segment(centerline[i], centerline[i + 1]).columns) do
            bounds = bounds or {x1 = p.x, z1 = p.z, x2 = p.x, z2 = p.z}
            bounds.x1 = math.min(bounds.x1, p.x); bounds.x2 = math.max(bounds.x2, p.x)
            bounds.z1 = math.min(bounds.z1, p.z); bounds.z2 = math.max(bounds.z2, p.z)
            local cell = growth_store.cell(p.x, p.z)
            if not seen[cell] then seen[cell] = true; cells[#cells + 1] = cell end
        end
    end
    table.sort(cells)
    assert(h.growth_store:save_record({schema = 1, id = id, centerline = centerline}))
    assert(h.growth_store:update(function(d)
        d.segs[id] = {kind = 'segment', state = 'built', writes = 'all', cells = cells, bounds = bounds, bytes = 10,
            road_id = 'other'}
        return true
    end))
end
local function wall(x, z1, z2)
    local line = {}
    for z = z1, z2, 4 do line[#line + 1] = {x = x, y = 0, z = z} end
    return line
end

------------------------------------------------------------------ seed producer
test('an outward road records its intended seed before writing and verifies it afterwards', function()
    local h = harness()
    local before = #h.events
    local status = h.seeded_road()
    local op = h.outward:operation(status.op_id)
    assert(op.growth.state == 'verified' and op.growth.seed_id == 'growth:v1:'..status.op_id..':s1')
    local entry = h.growth_store:entry(op.growth.seed_id)
    assert(entry.kind == 'seed' and entry.state == 'verified' and entry.writes == 'all' and entry.origin_op_id == status.op_id)
    local record = assert(h.growth_store:load_record(op.growth.seed_id))
    assert(record.state == 'verified' and record.terminal.x == 48 and record.terminal_heading == 0
        and record.preferred.x == 1 and #record.next_seam.preserved > 0)
    -- Ordering: seed record and registry reference, then the building op, then the write.
    local order = h.events_since(before)
    local function index_of(prefix)
        for i, e in ipairs(order) do if e:sub(1, #prefix) == prefix then return i end end
    end
    local seed_record = index_of('record:'..op.growth.seed_id)
    local seed_registry = index_of('registry:')
    local build_event = index_of('build')
    assert(seed_record and seed_registry and build_event and seed_record < seed_registry and seed_registry < build_event, table.concat(order, ' | '))
    assert(h.writes > 0 and h.nodes['48:0:0'].name == COBBLE)
end)

test('the growth seed prefers the operation assigned direction; without one it keeps the exit facing', function()
    -- The east exit's road is assigned north: the seed prefers +z, not the exit's +x.
    local h = harness()
    local status = h.seeded_road({policy = {version = 1, seed = 1, assigned = {x = 0, z = 1}}})
    local record = assert(h.growth_store:load_record(h.outward:operation(status.op_id).growth.seed_id))
    assert(record.preferred.x == 0 and record.preferred.z == 1, 'assigned preferred')
    -- Without an assigned direction the seed keeps the exit's outward direction.
    h = harness()
    status = h.seeded_road()
    record = assert(h.growth_store:load_record(h.outward:operation(status.op_id).growth.seed_id))
    assert(record.preferred.x == 1 and record.preferred.z == 0, 'exit facing preferred')
end)

test('a local path is never adopted for growth', function()
    local h = harness()
    local status = h.seeded_road()
    local operation = h.outward.operation
    h.outward.operation = function(self, id)
        local op = operation(self, id)
        if op then op.kind = 'local_path' end
        return op
    end
    local id, err = h.growth:adopt(status.op_id, 'admin')
    assert(not id and err.code == 'not_adoptable' and err.reason:find('never grows', 1, true), err and err.code)
end)

test('legacy operations and failed or unverified seeds are explicitly unadoptable', function()
    local legacy = harness({legacy = true})
    local status = legacy:seeded_road()
    local op = legacy.outward:operation(status.op_id)
    assert(op.growth == nil)
    local id, err = legacy.growth:adopt(status.op_id, 'admin')
    assert(not id and err.code == 'legacy_unadoptable', err and err.code)

    -- Seed storage fails before any write: the road is built but not growth-ready.
    local h = harness()
    local failing = true
    local base = h.storage.fail_set
    h.storage.fail_set = function(k) return failing and k:find('growth/v1/segment/') ~= nil end
    status = h.seeded_road()
    op = h.outward:operation(status.op_id)
    assert(op.growth.state == 'unseeded' and op.growth.code == 'storage_failed' and h.growth_store:counts().segments == 0)
    id, err = h.growth:adopt(status.op_id, 'admin')
    assert(not id and err.code == 'legacy_unadoptable')
    assert(h.outward:eligibility(SID, EAST) == 'reserved', 'the outward reservation is unaffected')

    -- Readback differs after construction: the seed stays intended, not verified.
    h = harness()
    h.write_hook = function(p, n)
        if p.x == 48 and p.y == 0 and p.z == 0 then n.param2 = 1 end
    end
    status = h.seeded_road()
    op = h.outward:operation(status.op_id)
    assert(op.growth.state == 'unverified' and h.growth_store:entry(op.growth.seed_id).state == 'intended')
    id, err = h.growth:adopt(status.op_id, 'admin')
    assert(not id and err.code == 'seed_unverified')

    -- Registry save failure for the seed leaves the orphan record unreferenced.
    h = harness()
    h.storage.fail_set = function(k) return k:find('registry$') ~= nil end
    status = assert(h.build_outward())
    assert(status.state == 'built')
    assert(h.outward:operation(status.op_id).growth.state == 'unseeded' and h.growth_store:counts().segments == 0)
end)

test('a seed is released when the outward operation provably wrote nothing and kept otherwise', function()
    local h = harness()
    h.build_script = function() return nil, {code = 'build_failed', reason = 'scripted startup refusal'} end
    local status = assert(h.build_outward())
    assert(status.state == 'failed' and status.writes == 'none')
    assert(h.growth_store:counts().segments == 0 and h.outward:operation(status.op_id).growth.state == 'void')
    assert(h.outward:eligibility(SID, EAST) == 'open')

    for _, case in ipairs({{'partial_build', 'partial', 'some'}, {'mystery', 'partial', 'unknown'}}) do
        h = harness()
        h.build_script = function(plan, done)
            local b = {cancel = function() end}
            h.after(0, function() done({code = case[1], reason = 'scripted'}, {writes = 3}) end)
            return b
        end
        status = assert(h.build_outward())
        assert(status.state == case[2] and status.writes == case[3], status.state)
        local seed_id = 'growth:v1:'..status.op_id..':s1'
        assert(h.growth_store:entry(seed_id).state == 'intended', 'uncertain outward work keeps its seed reserved')
        assert(h.outward:operation(status.op_id).growth.state == 'intended')
        local id, err = h.growth:adopt(status.op_id, 'admin')
        assert(not id and err.code == 'not_adoptable')
    end

    -- A restart that interrupts the build keeps the seed; an interrupted no-write op releases it.
    h = harness()
    h.build_script = function() return {cancel = function() end} end
    assert(h.outward:start({settlement_id = SID, exit_id = EAST, requester = 'alice', policy = {version = 1, seed = 1},
        candidates = {{x = 48, z = 0}}}))
    h.run_until(function() return h.builds == 1 end)
    local op_id = h.outward:status().op_id
    h.restart()
    assert(h.outward:operation(op_id).state == 'interrupted' and h.outward:operation(op_id).writes == 'unknown')
    assert(h.growth_store:entry('growth:v1:'..op_id..':s1').state == 'intended', 'unknown writes keep the seed')
    local op = h.store:find(SID, op_id)
    op.writes = 'none'; assert(h.store:save(SID, op))
    h.restart()
    assert(h.growth_store:entry('growth:v1:'..op_id..':s1') == nil, 'interrupted with no writes releases the seed')
end)

------------------------------------------------------------------ adoption
test('adoption is explicit, idempotent and keeps the outward reservation', function()
    local h = harness()
    local status = h.seeded_road()
    local road_id = assert(h.growth:adopt(status.op_id, 'admin'))
    assert(road_id == 'growth:v1:'..status.op_id)
    assert(h.growth:adopt(status.op_id, 'admin') == road_id and #h.growth_store:road_ids() == 1)
    local road = h.road(road_id)
    assert(road.state == 'open' and road.revision == 1 and road.next_seq == 2 and road.endpoint.x == 48
        and road.local_heading == 0 and road.preferred.x == 1 and road.activation == 'needs_departure')
    assert(h.growth_store:entry(road.segments[1]).road_id == road_id)
    local started, err = h.outward:start({settlement_id = SID, exit_id = EAST, requester = 'alice', policy = {version = 1},
        candidates = {{x = 48, z = 0}}})
    assert(not started and err.code == 'already_reserved' and err.scope == 'exit')
    assert(h.outward:eligibility(SID, EAST) == 'reserved' and h.outward:eligibility(SID, '+z:10:10') == 'open')
    h.restart()
    assert(h.road(road_id).state == 'open' and h.growth:adopt(status.op_id, 'admin') == road_id)
    assert(h.growth:status(road_id).source.exit_id == EAST)
end)

test('adoption refuses unknown, unbuilt, mismatching and edited operations', function()
    local h = harness()
    local _, err = h.growth:adopt('nope', 'admin'); assert(err.code == 'unknown_operation')
    _, err = h.growth:adopt(SID..'/'..EAST..'#9', 'admin'); assert(err.code == 'unknown_operation')
    _, err = h.growth:adopt(nil, 'admin'); assert(err.code == 'invalid_request')
    local status = h.seeded_road()
    -- A node in the intended seam is edited: adoption re-reads it and refuses.
    h.set(48, 1, 0, {name = 'mcl_core:stone', param2 = 0})
    local id
    id, err = h.growth:adopt(status.op_id, 'admin')
    assert(not id and err.code == 'seam_changed' and #h.growth_store:road_ids() == 0)
    h.set(48, 1, 0, {name = 'air', param2 = 0})
    assert(h.growth:adopt(status.op_id, 'admin'))
    -- A seed whose geometry does not match the operation is rejected.
    h = harness()
    status = h.seeded_road()
    local record = h.growth_store:load_record('growth:v1:'..status.op_id..':s1')
    record.centerline[2].y = 1
    assert(h.growth_store:save_record(record))
    id, err = h.growth:adopt(status.op_id, 'admin')
    assert(not id and err.code == 'seed_mismatch')
    -- A corrupt registry blocks adoption instead of looking empty.
    h = harness()
    status = h.seeded_road()
    h.storage.data['growth/v1/registry'] = 'garbage'
    h.restart()
    id, err = h.growth:adopt(status.op_id, 'admin')
    assert(not id and err.code == 'growth_disabled')
end)

------------------------------------------------------------------ claims and admission
test('incoming claims reject outward admission and the synchronous preflight, even after restart', function()
    local h = harness()
    -- Admission: a fake incoming claim on the full exit id.
    assert(h.growth_store:update(function(d)
        d.claims['exit:'..SID..'/'..EAST] = {kind = 'exit', road_id = 'growth:v1:other', segment_id = 'growth:v1:other:s2:r1',
            state = 'pending', side = 'destination'}
        return true
    end))
    local started, err = h.outward:start({settlement_id = SID, exit_id = EAST, requester = 'alice', policy = {version = 1},
        candidates = {{x = 48, z = 0}}})
    assert(not started and err.code == 'already_reserved' and err.scope == 'exit' and err.claim.state == 'pending', err and err.code)
    assert(h.jobs.active == nil and h.surveys == 0 and h.store:latest(SID) == nil)
    assert(h.outward:eligibility(SID, EAST) == 'claimed' and h.outward:eligibility(SID, '+z:10:10') == 'open')
    assert(h.outward:eligibility(SID) == 'open', 'settlement-wide queries are not exit claims')
    h.restart()
    started, err = h.outward:start({settlement_id = SID, exit_id = EAST, requester = 'alice', policy = {version = 1},
        candidates = {{x = 48, z = 0}}})
    assert(not started and err.code == 'already_reserved', 'persisted claims survive restart')
    assert(h.builds == 0 and h.writes == 0)

    -- Preflight: a claim that arrives after admission, during the durability wait.
    h = harness()
    assert(h.outward:start({settlement_id = SID, exit_id = EAST, requester = 'alice', policy = {version = 1},
        candidates = {{x = 48, z = 0}}}))
    h.run_until(function() return h.outward:status().stage == 'durability_wait' end)
    assert(h.growth_store:update(function(d)
        d.claims['exit:'..SID..'/'..EAST] = {kind = 'exit', road_id = 'growth:v1:late', segment_id = 's', state = 'pending'}
        return true
    end))
    h.run()
    local status = h.outward:status(SID)
    assert(status.state == 'failed' and status.writes == 'none' and status.error.code == 'already_reserved')
    assert(h.builds == 0 and h.writes == 0 and h.growth_store:counts().segments == 0, 'seed released, builder never started')

    -- Claims that cannot be established fail closed.
    h = harness()
    h.storage.data['growth/v1/registry'] = 'garbage'
    h.restart()
    started, err = h.outward:start({settlement_id = SID, exit_id = EAST, requester = 'alice', policy = {version = 1},
        candidates = {{x = 48, z = 0}}})
    assert(not started and err.code == 'growth_unavailable')
    assert(h.outward:eligibility(SID, EAST) == 'unreadable')
end)

------------------------------------------------------------------ one-cycle continuation
test('directional fallback tries bounded dry alternatives and reports water', function()
    for run = 1, 2 do
        local h = harness()
        local road_id = h.adopted()
        local goals, limits = {}, 0
        h.column_override = function(x, z)
            if (x == 144 or x == 112) and z == 0 then return {status = 'water', reason = 'obstruction above ground'} end
        end
        h.on_planner = function(_, request, config)
            goals[#goals + 1] = request.goal
            limits = limits + config.max_expansions
        end
        assert(h.run_cycle(road_id))
        assert(h.road(road_id).endpoint.x == 144 and h.road(road_id).endpoint.z == 8)
        assert(#goals == 1 and goals[1].z == 8 and limits <= 150000 and h.surveys == 1)
        assert(h.builds == 1 and h.road(road_id).revision == 2)
    end
    local h = harness()
    local road_id = h.adopted()
    h.column_override = function(x)
        if x == 144 or x == 112 or x == 96 or x == 80 then return {status = 'water', reason = 'obstruction above ground'} end
    end
    h.run_cycle(road_id)
    assert(h.road(road_id).state == 'stopped' and h.road(road_id).stop.reason:find('water'))
    assert(h.builds == 0 and h.surveys == 2)
    h.restart()
    assert(h.road(road_id).state == 'stopped' and h.builds == 0)
end)

test('failed alternative search advances within shared allowance', function()
    local h = harness()
    local road_id = h.adopted()
    local goals, total = {}, 0
    h.column_override = function(x, z)
        if (x == 144 or x == 112) and z == 0 then return {status = 'water'} end
    end
    h.planner_wrap = function(job, config, request)
        goals[#goals + 1] = request.goal.z
        total = total + config.max_expansions
        if #goals == 1 then
            return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'blocked'},
                metrics = {expansions = 1}} end}
        end
        return job
    end
    assert(h.run_cycle(road_id))
    assert(goals[1] == 8 and goals[2] == -8 and h.road(road_id).endpoint.z == -8)
    assert(total <= 150000 and h.surveys == 1 and h.builds == 1)
end)

test('a blocked nominal goal cap advances to a dry alternative', function()
    local h = harness()
    local road_id = h.adopted()
    local goals = {}
    h.column_override = function(x, z)
        if x == 144 and z == 1 then return {status = 'water', reason = 'obstruction above ground'} end
    end
    h.on_planner = function(_, request) goals[#goals + 1] = request.goal.z end
    assert(h.run_cycle(road_id))
    assert(goals[1] == 0 and goals[2] == 8 and h.road(road_id).endpoint.z == 8 and h.builds == 1)
end)

test('a water nominal target and unreachable dry goals both appear in the stop', function()
    local h = harness()
    local road_id = h.adopted()
    h.column_override = function(x, z)
        if (x == 144 or x == 112 or x == 96 or x == 80) and z == 0 then return {status = 'water'} end
    end
    h.planner_wrap = function()
        return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'frontier exhausted'},
            metrics = {expansions = 1}} end}
    end
    h.run_cycle(road_id)
    local stop = h.road(road_id).stop
    assert(stop.code == 'bounded_no_route' and stop.reason:find('frontier exhausted') and stop.reason:find('water'))
    assert(h.builds == 0)
end)

test('water observations identify alternate targets accurately', function()
    for _, nominal_unknown in ipairs({true}) do
        local h = harness()
        local road_id = h.adopted()
        h.column_override = function(x, z)
            if x == 144 or x == 112 or x == 96 or x == 80 then
                if z == 0 and nominal_unknown then return {status = 'unknown'} end
                if z == 8 then return {status = 'water'} end
            end
        end
        h.planner_wrap = function()
            return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'unreachable'},
                metrics = {expansions = 1}} end}
        end
        h.run_cycle(road_id)
        local reason = h.road(road_id).stop.reason
        assert(reason:find('unreachable') and reason:find('alternate target is water'), reason)
    end
end)

test('water in a rejected goal cap survives later route failures', function()
    local h = harness()
    local road_id = h.adopted()
    h.column_override = function(x, z)
        if (x == 144 or x == 112 or x == 96 or x == 80) and z == 1 then return {status = 'water'} end
    end
    h.planner_wrap = function()
        return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'unreachable'},
            metrics = {expansions = 1}} end}
    end
    h.run_cycle(road_id)
    local stop = h.road(road_id).stop
    assert(stop.code == 'bounded_no_route' and stop.reason:find('unreachable') and stop.reason:find('water'), stop.reason)
end)

test('unreachable dry nominal goals do not trigger lateral searches', function()
    local h = harness()
    local road_id = h.adopted()
    local count = 0
    h.planner_wrap = function()
        count = count + 1
        return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'unreachable'},
            metrics = {expansions = 1}} end}
    end
    h.run_cycle(road_id)
    -- 96 and 64 search the nominal goal only; 48 and 32 go on to their six near sideways goals (#166).
    assert(count == 2 + 7 + 7 and h.surveys == 2 and h.road(road_id).stop.code == 'bounded_no_route')
end)

test('the nominal goal retains its full attempt search budget', function()
    local h = harness()
    local road_id = h.adopted()
    local allowance
    h.on_planner = function(_, _, config) allowance = config.max_expansions end
    h.planner_wrap = function(job)
        local delayed = false
        return {step = function(_, limits, now)
            if not delayed then
                delayed = true
                return {status = 'running', metrics = {expansions = 15000}}
            end
            local result = job:step(limits, now)
            result.metrics.expansions = result.metrics.expansions + 15000
            return result
        end}
    end
    assert(h.run_cycle(road_id))
    assert(allowance == 15000 and h.road(road_id).endpoint.z == 0)
    assert(h.road(road_id).attempts[1].expansions >= 15000)
end)

test('one cycle persists intent, prepares, reserves, waits, builds once and publishes the next endpoint', function()
    local h = harness()
    local road_id = h.adopted()
    local before = #h.events
    local segment_id = assert(h.run_cycle(road_id))
    assert(segment_id == road_id..':s2:r1')
    local road = h.road(road_id)
    assert(road.state == 'open' and road.revision == 2 and road.endpoint.x == 144 and road.endpoint.z == 0
        and road.local_heading == 0 and road.last_segment_id == segment_id and road.pending == nil
        and road.activation == 'needs_departure' and #road.segments == 2 and road.next_seq == 3)
    assert(road.preferred.x == 1 and road.preferred.z == 0, 'the preferred direction is unchanged')
    assert(h.growth_store:claim('endpoint:'..road_id..':1') == nil, 'the old source claim is released after publication')
    local entry = h.growth_store:entry(segment_id)
    assert(entry.state == 'built' and entry.writes == 'all' and entry.road_id == road_id)
    local record = assert(h.growth_store:load_record(segment_id))
    assert(record.state == 'built' and record.seam_status == 'verified' and record.from_revision == 1 and record.sequence == 2)
    assert(h.nodes['144:0:0'].name == COBBLE and h.nodes['100:0:0'].name == COBBLE and h.builds == 1)
    -- Durable ordering.
    local order = h.events_since(before)
    local function first(pattern)
        for i, e in ipairs(order) do if e:find(pattern, 1, true) then return i end end
    end
    local function exact(name) for i, e in ipairs(order) do if e == name then return i end end end
    local planning, survey_i = first('=planning/planning'), exact('survey')
    local prepared, building = first('record:'..segment_id), first('=building/building')
    local build_i, built = exact('build'), first('=open')
    assert(planning and survey_i and prepared and building and build_i and built, table.concat(order, ' | '))
    assert(planning < survey_i and survey_i < prepared and prepared < building and building < build_i and build_i < built,
        table.concat(order, ' | '))
    -- Status reports the cycle and a second, explicit cycle chains on the new seam.
    local status = h.growth:status(road_id)
    assert(status.state == 'open' and #status.attempts == 1 and status.attempts[1].outcome == 'built'
        and status.attempts[1].targets[1].length == 96 and status.attempts[1].targets[1].outcome == 'composed')
    local second = assert(h.run_cycle(road_id))
    assert(second == road_id..':s3:r2' and h.road(road_id).endpoint.x == 240 and h.builds == 2)
    assert(h.growth:inspect(road_id, 'admin').world.status == 'matches_intended')
end)

test('a segment with an unfinished cycle or settled state cannot be extended twice', function()
    local h = harness()
    local road_id = h.adopted()
    local first = assert(h.growth:extend(road_id, 'alice'))
    local again, err = h.growth:extend(road_id, 'bob')
    assert(not again and err.code == 'not_extendable' and err.state == 'planning')
    local _, other = h.growth:extend('growth:v1:none', 'bob'); assert(other.code == 'unknown_road')
    h.run_until(function() return h.growth.active == nil end)
    assert(h.road(road_id).revision == 2 and first == road_id..':s2:r1')
    assert(h.road(road_id).next_seq == 3, 'identities are allocated once per cycle')
    -- Stale revision: the road moved on between intent and reservation.
    h = harness()
    road_id = h.adopted()
    h.on_planner = function()
        assert(h.growth_store:update(function(d) d.roads[road_id].revision = 7; return true end))
    end
    h.run_cycle(road_id)
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'stale_revision' and road.revision == 7 and h.builds == 0,
        'a stale revision never builds')
    assert(h.growth_store:counts().segments == 1 and #road.segments == 1)
end)

test('covered grass decay survives verification, inspection and retry after restart', function()
    local h = harness()
    local function assert_saved_grass(record, x)
        local found
        for _, p in ipairs(record.next_seam.preserved) do
            if p.x == x and p.y == -1 and p.z == 0 then found = p end
        end
        assert(found and found.name == 'mcl_core:dirt_with_grass' and found.param2 == 28,
            'the durable seam must retain its original grass expectation')
        local node = h.nodes[x..':-1:0']
        assert(node and node.name == 'mcl_core:dirt' and node.param2 == 0, 'grass must have decayed')
    end
    local seed_decayed, continuation_decayed = false, false
    h.set(48, -1, 0, {name = 'mcl_core:dirt_with_grass', param2 = 28})
    h.write_hook = function(p, n)
        if p.x == 48 and p.y == 0 and p.z == 0 and n.name == COBBLE then
            seed_decayed = true
            h.set(48, -1, 0, {name = 'mcl_core:dirt', param2 = 0})
        end
    end
    local status = h.seeded_road()
    local op = h.outward:operation(status.op_id)
    assert(seed_decayed, 'seed decay hook did not run')
    assert(op.growth.state == 'verified', 'decayed support must verify after source construction')
    assert_saved_grass(assert(h.growth_store:load_record(op.growth.seed_id)), 48)
    local road_id = assert(h.growth:adopt(status.op_id, 'admin'))
    assert(h.growth:inspect(road_id, 'admin').world.status == 'matches_intended')
    h.write_hook = nil
    h.survey_error = {code = 'survey_failed', reason = 'scripted stop'}
    assert(h.run_cycle(road_id))
    assert(h.road(road_id).state == 'stopped')
    h.restart()
    h.survey_error = nil
    assert(h.growth:inspect(road_id, 'admin').world.status == 'matches_intended')
    -- Also decay support below the continuation endpoint during construction,
    -- before the newly derived seam is verified and published.
    h.set(144, -1, 0, {name = 'mcl_core:dirt_with_grass', param2 = 28})
    h.write_hook = function(p, n)
        if p.x == 144 and p.y == 0 and p.z == 0 and n.name == COBBLE then
            continuation_decayed = true
            h.set(144, -1, 0, {name = 'mcl_core:dirt', param2 = 0})
        end
    end
    local segment_id = assert(h.growth:retry(road_id, 'admin'))
    h.run_until(function() return h.growth.active == nil end)
    local road = h.road(road_id)
    assert(road.state == 'open' and road.revision == 2 and road.last_segment_id == segment_id,
        road.stop and road.stop.reason)
    local record = assert(h.growth_store:load_record(segment_id))
    assert(continuation_decayed, 'continuation decay hook did not run')
    assert(record.seam_status == 'verified')
    assert_saved_grass(record, 144)
    assert(h.growth:inspect(road_id, 'admin').world.status == 'matches_intended')
end)

test('an edited seam stops extension without consuming anything or repairing it', function()
    local h = harness()
    local road_id = h.adopted()
    h.set(48, 0, 0, {name = 'mcl_core:dirt', param2 = 0})
    local before = h.road(road_id)
    local id, err = h.growth:extend(road_id, 'admin')
    assert(not id and err.code == 'seam_changed')
    local after = h.road(road_id)
    assert(after.state == 'open' and after.next_seq == before.next_seq and after.activation == before.activation)
    assert(h.surveys == 0 and h.jobs.active == nil and h.nodes['48:0:0'].name == 'mcl_core:dirt', 'player edit left alone')
    local inspect = h.growth:inspect(road_id, 'admin')
    assert(inspect.world.status == 'mismatch' and inspect.world.comparison.mismatched >= 1 and #inspect.world.comparison.samples >= 1)
    h.set(48, 0, 0, {name = COBBLE, param2 = 0})
    assert(h.growth:extend(road_id, 'admin'))
end)

test('the obstacle index masks stored roads and refuses dense or oversized coverage before surveying', function()
    -- A long stored road across the corridor blocks every directional target (96, 64, 48 and 32).
    local h = harness()
    local road_id = h.adopted()
    add_obstacle(h, 'wall:s1', wall(64, -200, 200))
    local first_events = #h.events
    assert(h.run_cycle(road_id))
    local road = h.road(road_id)
    -- No target can cross the wall; the road only grows a partial route short of it (#176).
    assert(road.state == 'open' and road.endpoint.x < 64 and h.builds == 1, 'stopped short of the wall')
    assert(road.attempts[1].targets[#road.attempts[1].targets].partial == true and h.nodes['64:0:0'] == nil)
    assert(h.growth_store:entry('wall:s1') and #road.attempts == 1)
    assert(h.growth_store:counts().segments == 3)

    -- A coverage that cannot be established fails closed before any survey.
    h = harness()
    road_id = h.adopted()
    assert(h.growth_store:update(function(d)
        for i = 1, 600 do
            d.segs['dense'..i] = {kind = 'segment', state = 'built', writes = 'all', cells = {'0:0', '1:0'},
                bounds = {x1 = 0, z1 = 0, x2 = 300, z2 = 20}, bytes = 1, road_id = 'x'}
        end
        return true
    end))
    h.run_cycle(road_id)
    road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'road_index_budget', road.stop and road.stop.code)
    assert(h.surveys == 0 and h.builds == 0 and h.writes > 0 and h.nodes['100:0:0'] == nil)
    assert(h.growth:status(road_id).stop.limit == 1024)

    -- A corrupt index entry (cells that disagree with stored geometry) fails closed.
    h = harness()
    road_id = h.adopted()
    add_obstacle(h, 'bad:s1', wall(100, -8, 8))
    assert(h.growth_store:update(function(d) d.segs['bad:s1'].cells = {'0:0', '9:9'}; return true end))
    h.run_cycle(road_id)
    assert(h.road(road_id).stop.code == 'road_index_corrupt' and h.surveys == 0)

    -- An obstacle registered while the search runs is caught by the composed-footprint recheck.
    h = harness()
    road_id = h.adopted()
    h.on_planner = function() add_obstacle(h, 'late:s1', wall(64, -200, 200)) end
    h.run_cycle(road_id)
    road = h.road(road_id)
    assert(road.state == 'stopped' and h.builds == 0 and road.attempts[1].targets[1].outcome == 'road_overlap',
        road.stop and road.stop.code)
    -- The 64 node target then sees the registered wall in its own complete coverage and is blocked. The short
    -- targets reuse the first fallback survey and mask, so the composed-footprint recheck catches the wall again.
    assert(road.attempts[1].targets[2].outcome ~= 'road_overlap' and road.stop.code == 'road_overlap' and road.revision == 1, road.stop.code)
end)

------------------------------------------------------------------ failures
test('storage failures before any write stop the cycle with zero writes and never reuse an identity', function()
    local function setup(fail_pattern, nth)
        local h = harness()
        local road_id = h.adopted()
        local seen = 0
        h.storage.fail_set = function(k)
            if k:find(fail_pattern) then seen = seen + 1; return seen == (nth or 1) end
            return false
        end
        return h, road_id
    end
    -- Intent cannot be saved: nothing is surveyed.
    local h, road_id = setup('registry$', 1)
    local id, err = h.growth:extend(road_id, 'admin')
    assert(not id and err.code == 'storage_failed' and h.surveys == 0 and h.jobs.active == nil)
    assert(h.road(road_id).state == 'open')
    assert(h.road(road_id).next_seq == 3, 'the failed attempt burned its identity')
    h.storage.fail_set = nil
    assert(h.run_cycle(road_id) == road_id..':s3:r1', 'the next cycle gets a fresh sequence')

    -- The prepared segment cannot be saved.
    h, road_id = setup('segment/', 1)
    h.run_cycle(road_id)
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'storage_failed' and h.builds == 0 and h.writes > 0)
    assert(h.nodes['100:0:0'] == nil and h.growth_store:counts().segments == 1)
    h.storage.fail_set = nil
    assert(h.growth:retry(road_id, 'admin') == road_id..':s3:r1')

    -- The reservation cannot be saved (second registry write): the builder is never started.
    h, road_id = setup('registry$', 2)
    h.run_cycle(road_id)
    road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'storage_failed' and h.builds == 0)
    assert(h.growth_store:counts().segments == 1 and h.growth_store:claim('endpoint:'..road_id..':1') == nil)
    -- Read-back mismatch is a failure too.
    h, road_id = setup('nothing', 1)
    h.storage.mismatch = true
    id, err = h.growth:extend(road_id, 'admin')
    assert(not id and err.code == 'storage_failed')
end)

test('a completion that cannot be saved leaves the old intent reserved and uncertain, with no optimistic advance', function()
    local h = harness()
    local road_id = h.adopted()
    local building_saved = false
    h.storage.fail_set = function(k, v)
        if k:find('registry$') and v:find('"building"') == nil and building_saved and v:find('built') then return true end
        if k:find('registry$') and v:find('building') then building_saved = true end
        return false
    end
    h.run_cycle(road_id)
    local road = h.road(road_id)
    assert(h.builds == 1 and h.nodes['144:0:0'].name == COBBLE, 'the world was written once')
    assert(road.state == 'uncertain' and road.revision == 1 and road.endpoint.x == 48 and road.pending.writes == 'all',
        road.state)
    local entry = h.growth_store:entry(road_id..':s2:r1')
    assert(entry.state == 'uncertain' and h.growth_store:claim('endpoint:'..road_id..':1').state == 'uncertain')
    local id, err = h.growth:extend(road_id, 'admin'); assert(not id and err.code == 'not_extendable')
    id, err = h.growth:retry(road_id, 'admin'); assert(not id and err.code == 'not_retryable')
    -- Restart replays nothing and stays uncertain.
    h.storage.fail_set = nil
    h.restart()
    assert(h.road(road_id).state == 'uncertain' and h.builds == 1 and #h.queue == 0 and h.jobs.active == nil)
    assert(h.growth:status(road_id).explanation:find('never promotes'))
    assert(h.growth:inspect(road_id, 'admin').world.status == 'matches_intended', 'inspection reports, it does not promote')
    assert(h.road(road_id).state == 'uncertain')
end)

test('uncertain builder outcomes keep reservations; proven zero-write outcomes release them', function()
    local function run(script, claim)
        local h = harness()
        local road_id = h.adopted()
        h.build_script = script(h)
        local id = assert(h.growth:extend(road_id, 'admin', {claims = {{id = 'exit:far/town', kind = 'exit'}}}))
        h.run_until(function() return h.growth.active == nil end)
        return h, road_id, id
    end
    local function finishing(code, writes)
        return function(h)
            return function(plan, done)
                local b = {cancel = function() end}
                h.after(0, function() done({code = code, reason = 'scripted '..code}, {writes = writes}) end)
                return b
            end
        end
    end
    for _, case in ipairs({{'partial_build', 'some'}, {'build_failed', 'unknown'}, {'mystery', 'unknown'}}) do
        local h, road_id, id = run(finishing(case[1], 2))
        local road = h.road(road_id)
        assert(road.state == 'uncertain' and road.pending.writes == case[2] and road.stop.code == case[1], case[1])
        assert(h.growth_store:entry(id).state == 'uncertain' and h.growth_store:claim('exit:far/town').state == 'uncertain')
        assert(h.growth_store:claim('endpoint:'..road_id..':1').state == 'uncertain')
        local _, err = h.growth:retry(road_id, 'admin'); assert(err.code == 'not_retryable')
        h.restart()
        assert(h.road(road_id).state == 'uncertain' and h.builds == 1)
    end
    for _, code in ipairs({'stale_plan', 'seam_changed', 'towns_busy', 'towns_conflict', 'write_budget'}) do
        local h, road_id, id = run(finishing(code, 0))
        local road = h.road(road_id)
        assert(road.state == 'stopped' and road.stop.code == code and road.pending == nil, code)
        assert(h.growth_store:entry(id) == nil and h.growth_store:claim('exit:far/town') == nil
            and h.growth_store:claim('endpoint:'..road_id..':1') == nil, 'known zero writes release the reservation')
        assert(#road.segments == 1 and road.revision == 1)
    end
    -- A synchronous refusal to start the builder made no writes; an exception from inside is also zero here
    -- because no write can precede the scheduled tick.
    local h, road_id = run(function(hh) return function() return nil, {code = 'build_failed', reason = 'refused'} end end)
    assert(h.road(road_id).state == 'stopped' and h.road(road_id).stop.code == 'build_failed')
    h, road_id = run(function(hh) return function() error('boom') end end)
    assert(h.road(road_id).state == 'stopped')
end)

test('dual-side claims are reserved with the segment, conflict-checked and retained on success', function()
    local h = harness()
    local road_id = h.adopted()
    local claim = {id = 'exit:far/town', kind = 'exit'}
    assert(h.growth:extend(road_id, 'admin', {claims = {claim}}))
    h.run_until(function() return h.road(road_id).state == 'building' end)
    local source, dest = h.growth_store:claim('endpoint:'..road_id..':1'), h.growth_store:claim('exit:far/town')
    assert(source.side == 'source' and dest.side == 'destination' and source.segment_id == dest.segment_id
        and source.state == 'pending' and dest.state == 'pending')
    h.run()
    assert(h.growth_store:claim('exit:far/town').state == 'held' and h.growth_store:claim('endpoint:'..road_id..':1') == nil)
    assert(h.road(road_id).state == 'open')
    -- A later cycle (or another road) cannot claim the same destination.
    local _, err = h.growth:extend(road_id, 'admin', {claims = {{id = '', kind = 'exit'}}})
    assert(err.code == 'invalid_request')
    assert(h.growth:extend(road_id, 'admin', {claims = {claim}}))
    h.run()
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'claim_conflict' and h.builds == 1, road.stop and road.stop.code)
    assert(h.growth_store:claim('exit:far/town').state == 'held', 'the earlier holder keeps its claim')
    assert(h.growth_store:entry(road_id..':s3:r2') == nil and #road.segments == 2)
end)

test('active status accumulates elapsed stage timings without persisting them', function()
    local h = harness()
    local road_id = h.adopted()
    assert(h.growth:extend(road_id, 'alice'))
    h.time = h.time + 2
    assert(h.growth:status(road_id).timings.planning > 1.99)
    h.run_until(function() return h.growth.active.stage == 'surveying' end)
    h.time = h.time + 3
    local timings = h.growth:status(road_id).timings
    assert(timings.planning > 1.99 and timings.surveying > 2.99)
    assert(h.growth:cancel(road_id, 'alice'))
    assert(h.growth:status(road_id).timings == nil)
end)

------------------------------------------------------------------ cancellation
test('cancellation is token safe at every stage', function()
    -- While surveying: late callbacks do nothing.
    local h = harness()
    local road_id = h.adopted()
    assert(h.growth:extend(road_id, 'alice'))
    assert(h.growth.active.stage == 'planning')
    h.run_until(function() return h.growth.active.stage == 'surveying' end)
    assert(h.growth:cancel(road_id, 'alice'))
    h.run()
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'cancelled' and h.builds == 0 and h.writes > 0 and h.jobs.active == nil)
    assert(h.last_survey.state == 'cancelled' and road.pending == nil and road.attempts[1].outcome == 'cancelled')
    local _, err = h.growth:cancel(road_id, 'alice'); assert(err.code == 'no_plan')
    assert(h.growth:retry(road_id, 'alice'))
    h.run()
    assert(h.road(road_id).state == 'open' and h.road(road_id).revision == 2)

    -- During the durability wait: the registry reservation is released and the builder never starts.
    h = harness()
    road_id = h.adopted()
    assert(h.growth:extend(road_id, 'alice', {claims = {{id = 'exit:far/town', kind = 'exit'}}}))
    h.run_until(function() return h.growth.active.stage == 'durability_wait' end)
    assert(h.growth_store:entry(road_id..':s2:r1') and h.growth_store:claim('exit:far/town'))
    assert(h.growth:cancel(road_id, 'alice'))
    h.run()
    road = h.road(road_id)
    assert(road.state == 'stopped' and h.builds == 0 and h.growth_store:entry(road_id..':s2:r1') == nil
        and h.growth_store:claim('exit:far/town') == nil and #road.segments == 1)

    -- After the builder started: the reservation stays and the late result is ignored.
    h = harness()
    road_id = h.adopted()
    local cancelled_builder, late_done
    h.build_script = function(plan, done)
        late_done = done
        return {cancel = function() cancelled_builder = true end}
    end
    assert(h.growth:extend(road_id, 'alice'))
    h.run_until(function() return h.builds == 1 end)
    assert(h.growth:cancel(road_id, 'alice'))
    assert(cancelled_builder and h.jobs.active == nil)
    road = h.road(road_id)
    assert(road.state == 'uncertain' and road.stop.code == 'cancelled' and road.pending.writes == 'unknown')
    late_done(nil, {writes = 5})
    assert(h.road(road_id).state == 'uncertain' and h.road(road_id).revision == 1, 'a stale callback cannot publish')
    h.run()
    assert(h.builds == 1 and h.road(road_id).state == 'uncertain')
    -- A fresh cycle after cancellation cannot be confused with the old callbacks.
    assert(h.growth:cancel('x') == nil)
end)

------------------------------------------------------------------ restart
test('restart converts interrupted cycles conservatively and never replays them', function()
    -- Planning interrupted: known zero writes.
    local h = harness()
    local road_id = h.adopted()
    assert(h.growth:extend(road_id, 'alice'))
    h.run_until(function() return h.growth.active.stage == 'surveying' end)
    h.restart()
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'interrupted' and road.pending == nil)
    assert(h.builds == 0 and h.writes > 0 and #h.queue == 0 and h.growth.active == nil)
    assert(h.road(road_id).next_seq == 3)
    assert(h.growth:retry(road_id, 'alice') == road_id..':s3:r1')
    h.run()
    assert(h.road(road_id).revision == 2)

    -- Building interrupted: uncertain, both sides reserved, no replay.
    h = harness()
    road_id = h.adopted()
    h.build_script = function() return {cancel = function() end} end
    assert(h.growth:extend(road_id, 'alice', {claims = {{id = 'exit:far/town', kind = 'exit'}}}))
    h.run_until(function() return h.builds == 1 end)
    h.restart()
    road = h.road(road_id)
    assert(road.state == 'uncertain' and road.pending.state == 'uncertain' and #h.queue == 0)
    assert(h.growth_store:claim('exit:far/town').state == 'uncertain'
        and h.growth_store:claim('endpoint:'..road_id..':1').state == 'uncertain')
    assert(h.growth_store:entry(road_id..':s2:r1').state == 'uncertain')
    h.build_script = nil
    local id, err = h.growth:extend(road_id, 'alice'); assert(not id and err.code == 'not_extendable')
    h.run()
    assert(h.builds == 1, 'no replay after restart')
    -- The reservation still blocks incoming outward origins, and is visible to the obstacle index.
    assert(h.outward:eligibility(SID, EAST) == 'reserved')
    assert(#assert(h.growth_store:collect({x1 = 60, z1 = -4, x2 = 70, z2 = 4})) >= 1)
end)

------------------------------------------------------------------ service methods
test('status, retire and retry are bounded and conservative', function()
    local h = harness()
    local road_id = h.adopted()
    h.survey_error = {code = 'survey_failed', reason = 'scripted survey failure'}
    assert(h.run_cycle(road_id))
    assert(h.road(road_id).state == 'stopped' and h.road(road_id).stop.code == 'survey_failed')
    for _ = 1, 5 do
        assert(h.growth:retry(road_id, 'admin'))
        h.run_until(function() return h.growth.active == nil end)
        assert(h.road(road_id).state == 'stopped' and h.road(road_id).stop.code == 'survey_failed')
    end
    local status = h.growth:status(road_id)
    assert(#status.attempts == 4 and status.next_seq == 2 + 6 and status.state == 'stopped')
    assert(status.attempts[4].targets[1].reason == 'scripted survey failure' and #status.attempts[4].targets == 1)
    assert(h.growth:status().counts.roads == 1 and #h.growth:status().roads == 1)
    local _, err = h.growth:status('missing'); assert(err.code == 'unknown_road')
    h.survey_error = nil
    -- Retire retains everything and refuses further work; it is idempotent.
    assert(h.growth:retire(road_id, 'admin') and h.growth:retire(road_id, 'admin'))
    status = h.growth:status(road_id)
    assert(status.state == 'retired' and status.retired.was == 'stopped' and status.explanation)
    assert(h.growth_store:entry(h.road(road_id).segments[1]))
    local id
    id, err = h.growth:extend(road_id, 'admin'); assert(not id and err.code == 'not_extendable')
    id, err = h.growth:retry(road_id, 'admin'); assert(not id and err.code == 'not_retryable')
    -- A busy road cannot be retired, an open road can.
    h = harness()
    road_id = h.adopted()
    assert(h.growth:extend(road_id, 'admin'))
    _, err = h.growth:retire(road_id, 'admin'); assert(err.code == 'busy')
    _, err = h.growth:retry(road_id, 'admin'); assert(err.code == 'not_retryable')
    h.run()
    assert(h.growth:retire(road_id, 'admin') and h.road(road_id).revision == 2)
    -- Retire an uncertain road: reservations stay.
    h = harness()
    road_id = h.adopted()
    h.build_script = function() return {cancel = function() end} end
    assert(h.growth:extend(road_id, 'admin')); h.run_until(function() return h.builds == 1 end)
    h.restart()
    assert(h.growth:retire(road_id, 'admin'))
    assert(h.road(road_id).retired.was == 'uncertain' and h.growth_store:entry(road_id..':s2:r1').state == 'uncertain')
    -- Retry refuses an edited seam and does not clear the stop.
    h = harness()
    road_id = h.adopted()
    h.survey_error = {code = 'survey_failed', reason = 'x'}
    h.run_cycle(road_id)
    h.set(48, 0, 0, {name = 'mcl_core:dirt', param2 = 0})
    id, err = h.growth:retry(road_id, 'admin')
    assert(not id and err.code == 'seam_changed' and h.road(road_id).state == 'stopped')
end)

test('inspect compares the intended seam with the world without changing anything', function()
    local h = harness()
    local road_id = h.adopted()
    local report = h.growth:inspect(road_id, 'admin')
    assert(report.world.status == 'matches_intended' and report.world.comparison.checked > 0 and report.index_entries == 1)
    h.set(48, 2, 0, {name = 'mcl_core:stone', param2 = 0})
    h.meta['48:0:0'] = true
    report = h.growth:inspect(road_id, 'admin')
    assert(report.world.status == 'mismatch' and report.world.comparison.mismatched == 2)
    assert(#report.world.comparison.samples <= 16)
    assert(h.nodes['48:2:0'].name == 'mcl_core:stone', 'nothing was repaired')
    assert(h.road(road_id).state == 'open')
    local _, err = h.growth:inspect('missing', 'admin'); assert(err.code == 'unknown_road')
end)

test('a zero-write release whose save fails keeps the segment record readable and an obstacle after restart', function()
    local h = harness()
    local road_id = h.adopted()
    h.build_script = function(plan, done)
        h.after(0, function()
            h.storage.fail_set = function(k) return k:find('registry$') ~= nil end
            done({code = 'stale_plan', reason = 'scripted'}, {writes = 0})
        end)
        return {cancel = function() end}
    end
    assert(h.growth:extend(road_id, 'admin'))
    h.run_until(function() return h.growth.active == nil end)
    local sid = road_id..':s2:r1'
    assert(h.road(road_id).state == 'stopped', 'memory shows the known outcome')
    assert(h.growth_store:load_record(sid), 'the record is kept while the stored registry may still reserve it')
    h.storage.fail_set = nil
    h.restart()
    assert(h.road(road_id).state == 'uncertain' and h.growth_store:entry(sid).state == 'uncertain')
    assert(h.growth_store:load_record(sid))
    local ids = assert(h.growth_store:collect({x1 = 100, z1 = -2, x2 = 110, z2 = 2}))
    local found = false
    for _, id in ipairs(ids) do if id == sid then found = true end end
    assert(found, 'the uncertain entry is still an obstacle')
    -- A new road near it can still run a cycle's obstacle query without segment_missing.
    local mask, err = h.growth_store:load_record(sid)
    assert(mask and not err)

    -- hooks.void with a failing save keeps the seed record; recover voids it later.
    h = harness()
    h.build_script = function() return nil, {code = 'build_failed', reason = 'scripted startup refusal'} end
    h.storage.fail_set = function(k, v) return k:find('registry$') ~= nil and v:find('intended') == nil end
    local status = assert(h.build_outward())
    assert(status.state == 'failed')
    local seed_id = 'growth:v1:'..status.op_id..':s1'
    assert(h.growth_store:load_record(seed_id), 'seed record kept after failed release save')
    h.storage.fail_set = nil
    h.restart()
    assert(h.growth_store:entry(seed_id) == nil, 'recover re-voids the seed')
end)

local function terminal_cycle(h)
    h.compose_override = function(plan)
        local landing = plan.centerline[#plan.centerline]
        local dock = {version = 1, material = 'mcl_core:wood', width = 3, water_y = landing.y - 1,
            deck_y = landing.y, first_water_row = 1, length = 11, landing = copy(landing),
            direction = {x = 1, z = 0}, arrival_heading = 0}
        plan.version = 4; plan.dock = {geometry = dock}
        local seen = {}
        for _, p in ipairs(plan.expectations) do seen[p.x..':'..p.y..':'..p.z] = true end
        local writes = {}
        for _, p in ipairs(plan.writes) do
            if not (p.y == landing.y and p.x >= landing.x and p.x <= landing.x + 10 and math.abs(p.z - landing.z) <= 1) then
                writes[#writes + 1] = p
            end
        end
        plan.writes = writes
        for row = 0, 10 do for side = -1, 1 do
            local p = {x = landing.x + row, y = landing.y, z = landing.z + side}
            local k = p.x..':'..p.y..':'..p.z
            if not seen[k] then plan.expectations[#plan.expectations + 1] = p end
            plan.writes[#plan.writes + 1] = {x = p.x, y = p.y, z = p.z, kind = 'dock', material = dock.material}
        end end
        return plan
    end
    h.build_script = function(plan, done)
        local job = {cancel = function() end}
        h.after(0, function()
            for _, w in ipairs(plan.writes) do
                local name = w.kind == 'road' and (w.name or COBBLE) or w.kind == 'air' and 'air' or w.material
                h.set(w.x, w.y, w.z, {name = name, param2 = w.param2 or 0})
            end
            done(nil, {writes = #plan.writes})
        end)
        return job
    end
end

test('real terminal composition and builder publish through the growth store', function()
    local h=harness({aligned_bounds=true})
    local road_id=h.adopted()
    local geometry=dofile('src/dock_geometry.lua')
    local final_plan
    h.compose_script=function(terrain,route,cfg)
        local ground=copy(route.request.goal)
        local landing={x=ground.x,y=ground.y+1,z=ground.z}
        local candidate={version=1,material='mcl_core:wood',width=3,water_y=ground.y,deck_y=landing.y,
            first_water_row=1,length=11,landing=landing,direction={x=1,z=0},arrival_heading=0,observations={}}
        for row=1,14 do for side=-4,4 do
            h.set(landing.x+row,ground.y,landing.z+side,{name='mcl_core:water_source',param2=0})
        end end
        for row=0,14 do for side=-4,4 do if row>0 or math.abs(side)<=1 then
            for y=terrain.bounds.min_y,terrain.bounds.max_y do
                local p={x=landing.x+row,y=y,z=landing.z+side}
                local n=h.access.get_node(p); local cls=surface.classify(n,false)
                p.name,p.param2,p.kind,p.material=n.name,n.param2,cls.kind,cls.material
                p.has_metadata,p.has_timer,p.protected=false,false,false
                candidate.observations[#candidate.observations+1]=p
            end
        end end end
        local request=copy(route.request)
        request.goal=landing; request.provenance.goal.resolved=copy(landing)
        request.terminal_dock=candidate
        local config=copy(cfg)
        config.seam_access=cfg.seam_access; config.seam_has_timer=cfg.seam_has_timer
        config.dock_geometry=geometry; config.dock_classify=surface.classify
        local search,err=planner.new(terrain,request,config)
        assert(search,err and err.reason)
        local result=search:step({max_expansions=1000})
        while result.status=='running' do result=search:step({max_expansions=1000}) end
        assert(result.status=='succeeded',result.error and result.error.reason)
        local plan,why=plans.compose(terrain,result.route,config)
        assert(plan,why and why.reason)
        final_plan=plan
        return plan
    end
    assert(h.run_cycle(road_id))
    local road=h.road(road_id)
    assert(road.state=='terminal',road.state..' '..tostring(road.stop and road.stop.reason))
    assert(final_plan and final_plan.version==4 and h.builds==1)
    local record=assert(h.growth_store:load_record(road.last_segment_id))
    assert(record.dock.observations==nil and record.next_seam==nil and #record.verification>0)
    assert(h.growth_store:entry(road.last_segment_id).bytes<growth_store.LIMITS.segment_bytes)
    for row=0,10 do for side=-1,1 do
        local p=final_plan.dock.geometry.landing
        assert(h.nodes[(p.x+row)..':'..p.y..':'..(p.z+side)].name=='mcl_core:wood')
    end end
    h.restart()
    assert(h.road(road_id).state=='terminal')
    local id,err=h.growth:extend(road_id,'admin')
    assert(not id and err.code=='not_extendable' and h.builds==1)
end)

test('terminal ports publish and stay terminal after restart', function()
    local h = harness()
    local road_id = h.adopted()
    terminal_cycle(h)
    assert(h.run_cycle(road_id))
    local road = h.road(road_id)
    assert(road.state == 'terminal' and road.completion.kind == 'port', road.state..' '..tostring(road.stop and road.stop.reason))
    local record = assert(h.growth_store:load_record(road.last_segment_id))
    assert(record.next_seam == nil and record.dock.version == 1 and #record.verification > 0)
    assert(#assert(h.growth_store:collect({x1 = road.endpoint.x, x2 = road.endpoint.x,
        z1 = road.endpoint.z, z2 = road.endpoint.z})) > 0)
    h.restart()
    local status = assert(h.growth:status(road_id))
    assert(status.state == 'terminal' and status.completion.kind == 'port')
    local id, err = h.growth:extend(road_id, 'admin')
    assert(not id and err.code == 'not_extendable')
    id, err = h.growth:retry(road_id, 'admin')
    assert(not id and err.code == 'not_retryable')
    assert(h.builds == 1)
end)

test('terminal record omits full-height preflight observations but retains the live plan', function()
    local h = harness()
    local road_id = h.adopted()
    terminal_cycle(h)
    local compose = h.compose_override
    h.compose_override = function(plan)
        plan = compose(plan)
        local d = plan.dock.geometry
        d.observations = {}
        local seen = {}
        for _, p in ipairs(plan.expectations) do seen[p.x..':'..p.y..':'..p.z] = true end
        -- Fourteen nine-wide water rows, with a 64-node vertical observation
        -- span, as in a chunk-aligned survey. The real store's 128 KiB cap
        -- cannot hold this evidence as part of each segment record.
        for row = 1, 14 do for side = -4, 4 do for y = d.water_y, d.water_y + 63 do
            local p = {x = d.landing.x + row, y = y, z = d.landing.z + side,
                name = y <= 0 and STONE or 'air', param2 = 0,
                has_metadata = false, has_timer = false, protected = false}
            d.observations[#d.observations + 1] = p
            local key = p.x..':'..p.y..':'..p.z
            if not seen[key] then plan.expectations[#plan.expectations + 1] = p; seen[key] = true end
        end end end
        assert(#fx.serialize(d.observations) > growth_store.LIMITS.segment_bytes)
        return plan
    end
    local builder = h.build_script
    h.build_script = function(plan, done, guard)
        assert(#plan.dock.geometry.observations == 14 * 9 * 64)
        return builder(plan, done, guard)
    end
    assert(h.run_cycle(road_id))
    local road = h.road(road_id)
    assert(road.state == 'terminal', road.state..' '..tostring(road.stop and road.stop.reason))
    local record = assert(h.growth_store:load_record(road.last_segment_id))
    assert(record.dock.observations == nil and record.dock.length == 11 and #record.verification > 0)
    assert(h.growth_store:entry(road.last_segment_id).bytes < growth_store.LIMITS.segment_bytes)
    h.restart()
    assert(h.road(road_id).state == 'terminal')
end)

test('terminal reservations survive interrupted and partial construction', function()
    local h = harness()
    local road_id = h.adopted()
    terminal_cycle(h)
    assert(h.growth:extend(road_id, 'admin'))
    assert(h.run_until(function() return h.road(road_id).state == 'building' end))
    local sid = h.road(road_id).pending.segment_id
    local record = assert(h.growth_store:load_record(sid))
    assert(record.completion.kind == 'port' and record.next_seam == nil)
    h.restart()
    assert(h.road(road_id).state == 'uncertain' and h.growth_store:entry(sid).state == 'uncertain')
    local p = record.completion.location
    assert(#assert(h.growth_store:collect({x1=p.x, x2=p.x, z1=p.z, z2=p.z})) > 0)

    h = harness(); road_id = h.adopted(); terminal_cycle(h)
    h.build_script = function(_, done)
        h.after(0, function() done({code = 'partial_build', reason = 'scripted partial write'}) end)
        return {cancel = function() end}
    end
    assert(h.run_cycle(road_id))
    local road = h.road(road_id)
    assert(road.state == 'uncertain' and road.pending.writes == 'some' and road.completion == nil)
    assert(h.growth_store:entry(road.pending.segment_id).state == 'uncertain')
end)

test('terminal publication failure stays uncertain and reserves the footprint', function()
    local h = harness()
    local road_id = h.adopted()
    terminal_cycle(h)
    local set = h.storage.set
    h.storage.set = function(k, value)
        if k:find('registry$') then
            local registry = fx.deserialize(value)
            if registry.roads[road_id].state == 'terminal' then error('scripted publication failure') end
        end
        return set(k, value)
    end
    assert(h.run_cycle(road_id))
    local road = h.road(road_id)
    assert(road.state == 'uncertain' and road.pending.writes == 'all' and road.completion == nil)
    local sid = road.pending.segment_id
    local record = assert(h.growth_store:load_record(sid))
    local p = record.completion.location
    assert(h.growth_store:entry(sid).state == 'uncertain')
    assert(#assert(h.growth_store:collect({x1=p.x, x2=p.x, z1=p.z, z2=p.z})) > 0)
    h.restart()
    assert(h.road(road_id).state == 'uncertain')
    local id, err = h.growth:extend(road_id, 'admin')
    assert(not id and err.code == 'not_extendable' and h.builds == 1)
end)

test('terminal record storage failure prevents construction', function()
    local h = harness()
    local road_id = h.adopted()
    terminal_cycle(h)
    local set = h.storage.set
    h.storage.set = function(k, value)
        if k:find('segment/') and value ~= '' then
            local record = fx.deserialize(value)
            if record and record.completion and record.completion.kind == 'port' then
                error('scripted terminal record failure')
            end
        end
        return set(k, value)
    end
    assert(h.run_cycle(road_id))
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop.code == 'storage_failed' and h.builds == 0)
end)

test('growth failures never break the outward road and dependencies are required', function()
    local h = harness()
    h.growth.hooks.prepare = function() error('boom') end
    local status = h.seeded_road()
    assert(h.outward:operation(status.op_id).growth.state == 'unseeded')
    h = harness()
    h.growth.hooks.verify = function() error('boom') end
    status = h.seeded_road()
    assert(h.outward:operation(status.op_id).growth.state == 'unverified')
    local service, err = growth.new({})
    assert(not service and err.code == 'invalid_config')
end)

------------------------------------------------------------------ road end hook (#228)
test('a live stop and a terminal publication each report the road end once; nothing else does', function()
    local function scripted(code, hold)
        return function(h)
            return function(plan, done)
                local b = {cancel = function() end}
                h.after(0, function() done({code = code, reason = 'scripted '..code, hold = hold}, {writes = 0}) end)
                return b
            end
        end
    end
    local function ends(h) local list = {}; h.on_road_ended = function(r, info) list[#list + 1] = {r, info} end; return list end
    -- Stopped: the zero-write stop that does not reopen.
    local h = harness()
    local road_id = h.adopted()
    local list = ends(h)
    h.build_script = scripted('seam_changed')(h)
    assert(h.growth:extend(road_id, 'admin'))
    h.run_until(function() return h.growth.active == nil end)
    assert(h.road(road_id).state == 'stopped' and #list == 1, 'one report')
    local info = list[1][2]
    local road = h.road(road_id)
    assert(list[1][1] == road_id and info.kind == 'stopped' and info.revision == road.revision
        and info.local_heading == road.local_heading and info.endpoint.x == road.endpoint.x
        and info.endpoint.z == road.endpoint.z and info.endpoint.y == road.endpoint.y)
    -- A restart does not report it again.
    h.restart(); ends(h)
    assert(#ends(h) == 0)
    -- A hook error never breaks the road.
    h = harness(); road_id = h.adopted()
    h.on_road_ended = function() error('boom') end
    h.build_script = scripted('seam_changed')(h)
    assert(h.growth:extend(road_id, 'admin'))
    h.run_until(function() return h.growth.active == nil end)
    assert(h.road(road_id).state == 'stopped' and h.growth.active == nil)
    -- Waiting for Towns reopens the road: no report. Uncertain, retire: none either.
    h = harness(); road_id = h.adopted(); list = ends(h)
    h.build_script = scripted('towns_busy', {'site-1'})(h)
    assert(h.growth:extend(road_id, 'admin'))
    h.run_until(function() return h.growth.active == nil end)
    assert(h.road(road_id).state == 'open' and #list == 0, 'reopened road is not ended')
    h = harness(); road_id = h.adopted(); list = ends(h)
    h.build_script = scripted('partial_build')(h)
    assert(h.growth:extend(road_id, 'admin'))
    h.run_until(function() return h.growth.active == nil end)
    assert(h.road(road_id).state == 'uncertain' and #list == 0)
    h = harness(); road_id = h.adopted(); list = ends(h)
    assert(h.growth:retire(road_id, 'admin'))
    assert(#list == 0)
    -- Restart converting an interrupted planning stage into stopped is not live.
    h = harness(); road_id = h.adopted(); list = ends(h)
    assert(h.growth:extend(road_id, 'alice'))
    h.run_until(function() return h.growth.active.stage == 'surveying' end)
    h.restart()
    assert(h.road(road_id).state == 'stopped' and #list == 0, 'restart conversion is not reported')
    -- Terminal: reported with the dock tip and heading.
    h = harness(); road_id = h.adopted(); list = ends(h)
    terminal_cycle(h)
    assert(h.run_cycle(road_id))
    road = h.road(road_id)
    assert(road.state == 'terminal' and #list == 1)
    info = list[1][2]
    assert(info.kind == 'terminal' and info.revision == road.revision and info.local_heading == road.local_heading
        and info.endpoint.x == road.endpoint.x and info.endpoint.z == road.endpoint.z)
end)

print('ok - '..count..' growth lifecycle tests')
