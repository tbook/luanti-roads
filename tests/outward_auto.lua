-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure tests for automatic outward starts (#42). Towns, players, the clock,
-- storage and the outward service are scripted; the real selection policy and
-- the real Towns exit normalizer run.
local auto = dofile('src/outward_auto.lua')
local policy = dofile('src/outward_policy.lua')
local cardinal = dofile('src/outward_cardinal.lua')
local adapter = dofile('src/towns_adapter.lua')
local fixture = dofile('tests/towns_fixture.lua')
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local local_path = dofile('src/local_path.lua')
assert(edges.set_raster(raster)); assert(local_path.set_dependencies(raster, edges))
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('outward auto '..name..': '..tostring(err)) end
    count = count + 1
end

local normalizer = adapter.new(function() return nil end)
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end

-- A town at (cx, cz) with one major gate per entry of dirs (default four).
local function exit_at(d, x, z, source)
    local e = fixture.exit(d, 'flat', 2)
    local dx, dz = x - e.columns[1].x, z - e.columns[1].z
    for _, c in ipairs(e.columns) do c.x = c.x + dx; c.z = c.z + dz end
    e.id = e.id:match('^(..)')..':'..e.columns[1].x..':'..e.columns[1].z
    e.source = source or 'street'
    return e
end
local function town(id, cx, cz, gates)
    local half = 40
    local exits = {}
    for _, g in ipairs(gates or {'+x', '-x'}) do
        if g == '+x' then exits[#exits+1] = exit_at({x=1, z=0}, cx + half + 10, cz)
        elseif g == '-x' then exits[#exits+1] = exit_at({x=-1, z=0}, cx - half - 10, cz)
        elseif g == '+x2' then exits[#exits+1] = exit_at({x=1, z=0}, cx + half + 10, cz + 20)
        elseif g == '-x2' then exits[#exits+1] = exit_at({x=-1, z=0}, cx - half - 10, cz + 20)
        elseif g == '+z' then exits[#exits+1] = exit_at({x=0, z=1}, cx, cz + half + 10)
        elseif g == 'minor' then exits[#exits+1] = exit_at({x=0, z=-1}, cx, cz - half - 10, 'wall_postern') end
    end
    local s = fixture.settlement(id, exits)
    s.center = {x=cx, y=1, z=cz}
    s.reservation = {min={x=cx-half, y=-10, z=cz-half}, max={x=cx+half, y=40, z=cz+half}}
    s.core = {x1=cx-half, z1=cz-half, x2=cx+half, z2=cz+half}; s.structures = {}
    return s
end

local function storage()
    local s = {data = {}, sets = 0}
    function s.get(key) return s.data[key] end
    function s.set(key, value)
        if s.fail then error('disk full') end
        s.sets = s.sets + 1; s.data[key] = value
    end
    return s
end
local function serialize(v)
    local function enc(x)
        if type(x) == 'table' then
            local parts = {}
            for k, y in pairs(x) do parts[#parts+1] = '['..enc(k)..']='..enc(y) end
            table.sort(parts)
            return '{'..table.concat(parts, ',')..'}'
        elseif type(x) == 'string' then return string.format('%q', x) end
        return tostring(x)
    end
    return 'return '..enc(v)
end
local function deserialize(text)
    local f = assert(loadstring(text)); setfenv(f, {}); return f()
end

-- World: clock, players, Towns registry, outward service and slot.
local function world(options)
    options = options or {}
    local w = {t = 1000, players = {}, towns = {}, store = options.storage or storage(), ops = {}, busy = false,
        started = {}, state = {}, fail_start = nil, active = nil, scans = 0, build = {}}
    w.towns_api = {}
    w.head = 0
    w.sequence_ids = {}
    function w.towns_api:completion_head()
        if w.unavailable then return nil, {code = 'towns_unavailable', reason = 'down'} end
        for _, s in ipairs(w.towns) do
            if not w.sequence_ids[s.id] then
                w.head = w.head + 1
                w.sequence_ids[s.id] = w.head
                s.completion_seq = s.completion_seq or w.head
            end
        end
        return w.head
    end
    function w.towns_api:scan(pos, radius, limit)
        w.scans = w.scans + 1
        if w.unavailable then return nil, {code = 'towns_unavailable', reason = 'down'} end
        local list = {}
        for _, s in ipairs(w.towns) do
            local d = math.sqrt((s.center.x - pos.x)^2 + (s.center.z - pos.z)^2)
            if d <= radius then list[#list+1] = {d = d, s = copy(s)} end
        end
        table.sort(list, function(a, b) if a.d ~= b.d then return a.d < b.d end return a.s.id < b.s.id end)
        local result = {}
        for i, e in ipairs(list) do if i <= 32 then result[#result+1] = e.s end end
        local returned = #result
        for _ = 1, w.drop_malformed or 0 do result[#result] = nil end
        return result, {truncation = 'none', returned = returned}
    end
    function w.towns_api:settlement(id)
        for _, s in ipairs(w.towns) do if s.id == id then return copy(s) end end
        return nil, {code = 'ineligible_settlement', status = 'not_found'}
    end
    function w.towns_api:exit(s, id) return normalizer:exit(s, id) end
    local service = {}
    function service:status(sid)
        -- The main service reports only its own operation; a local path belongs to the paths service.
        if sid == nil then return w.active and not w.active.path and copy(w.active) or nil end
        local op = w.state[sid]
        return op and copy(op) or nil
    end
    function service:operation(id)
        for _, op in pairs(w.build) do
            if op.op_id == id then return copy(op) end
        end
    end
    function service:eligibility(sid, eid)
        if w.active and w.active.settlement_id == sid then return 'active', {} end
        if eid and w.claimed and w.claimed[sid..'/'..eid] then return 'claimed', {} end
        local op = eid and w.build[sid..'/'..eid]
        if op and (op.state == 'built' or op.state == 'partial' or (op.state == 'interrupted' and op.writes ~= 'none')) then
            return 'reserved', {state = op.state}
        end
        return 'open'
    end
    local LETTER = {['0,1'] = 'N', ['1,0'] = 'E', ['0,-1'] = 'S', ['-1,0'] = 'W'}
    function service:served(sid)
        if w.unreadable_store then return nil, {code = 'unreadable', reason = 'store unreadable'} end
        local result = {}
        for _, op in pairs(w.build) do
            local d = op.assigned and LETTER[op.assigned.x..','..op.assigned.z]
            local status
            if op.settlement_id == sid and d then
                if op.state == 'built' or op.state == 'partial' or op.state == 'building' then status = 'served'
                elseif op.state == 'interrupted' and op.writes == 'unknown' then status = 'uncertain'
                elseif op.state == 'interrupted' and op.writes ~= 'none' then status = 'served' end
                if status then
                    result[d] = {op_id = op.op_id, exit_id = op.exit_id, state = op.state, writes = op.writes, status = status}
                end
            end
        end
        return result
    end
    function service:start(request)
        if w.fail_start then return nil, {code = w.fail_start, reason = 'scripted'} end
        if w.busy or w.active then return nil, {code = 'busy', reason = 'slot'} end
        w.started[#w.started+1] = request
        local op = {op_id = request.settlement_id..'/op'..#w.started, settlement_id = request.settlement_id,
            exit_id = request.exit_id, state = 'planning', active = true,
            assigned = request.policy and request.policy.assigned, writes = 'none'}
        w.active = op; w.state[request.settlement_id] = op
        return {op_id = op.op_id, state = 'planning'}
    end
    w.service = service
    -- The local path service (#250): the same slot and store, its own operations (never serving a direction).
    w.path_started, w.path_state = {}, {}
    local paths = {eligibility = service.eligibility}
    function paths:status(sid)
        if sid == nil then return w.active and w.active.path and copy(w.active) or nil end
        local op = w.path_state[sid]
        return op and copy(op) or nil
    end
    function paths:operation(id) return service:operation(id) end
    function paths:start(request)
        if w.fail_path_start then return nil, {code = w.fail_path_start, reason = 'scripted'} end
        if w.busy or w.active then return nil, {code = 'busy', reason = 'slot'} end
        assert(request.kind == 'local_path' and request.requester == 'country_roads:auto' and #request.candidates >= 1)
        w.path_started[#w.path_started+1] = request
        local op = {op_id = request.settlement_id..'/path'..#w.path_started, settlement_id = request.settlement_id,
            exit_id = request.exit_id, state = 'planning', active = true, writes = 'none', path = true}
        w.active = op; w.path_state[request.settlement_id] = op
        return {op_id = op.op_id, state = 'planning'}
    end
    w.paths_service = paths
    -- Where the town's main road runs (east-west, 60 north of the centre) unless w.no_roads.
    function w.road_map(s)
        local map = {}
        if w.no_roads then return map end
        for x = s.center.x - 70, s.center.x + 70 do map[x..':'..(s.center.z + 60)] = 1 end
        return map
    end
    function w.make_paths(extra)
        local e = {paths = {service = paths, destinations = function(s, desc)
            return local_path.destinations(s, desc, w.road_map(s), '4242')
        end}}
        for k, v in pairs(extra or {}) do e[k] = v end
        return w.make(e)
    end
    -- Finish the active operation with a terminal state.
    function w.finish(state, code, writes, hold)
        local op = w.active
        w.active = nil
        op.state = state; op.active = false
        op.writes = writes or ((state == 'built' or state == 'partial') and 'some' or 'none')
        if code then op.error = {code = code, hold = hold} end
        w.build[op.settlement_id..'/'..op.exit_id] = op
    end
    function w.make(extra)
        local o = {enabled = true, now = function() return w.t end, time = function() return w.t end,
            storage = w.store, serialize = serialize, deserialize = deserialize,
            connected = function()
                local names = {}
                for name in pairs(w.players) do names[#names+1] = name end
                table.sort(names); return names
            end,
            sample = function(name) return w.players[name] end,
            towns = w.towns_api, policy = policy, cardinal = cardinal, service = service,
            slot_busy = function() return w.busy or w.active ~= nil end,
            seed = function() return '4242' end}
        for k, v in pairs(extra or {}) do o[k] = v end
        local a = assert(auto.new(o))
        w.auto = a
        return a
    end
    -- Advance time and step until `seconds` have passed.
    function w.run(seconds)
        for _ = 1, seconds do w.t = w.t + 1; w.auto:step() end
    end
    return w
end

local function at(w, name, x, z) w.players[name] = {x = x, y = 10, z = z} end

test('a failure caused by a possible town site gives the attempt back and waits, per settlement', function()
    local w = world(); at(w, 'p', 0, 0); w.make(); w.run(2)
    w.towns = {town('auto:3:0', 200, 0, {'+x'}), town('auto:4:0', 20, 0, {'+x'})}
    w.run(15)
    local first = assert(w.active, 'a road started')
    local sid, exit_id = first.settlement_id, first.exit_id
    local function entry(id)
        for _, e in ipairs(w.auto:status().pending_list) do if e.settlement_id == id then return e end end
    end
    assert(entry(sid).starts == 1 and entry(sid).tried == 1)
    w.finish('failed', 'bounded_no_route', 'none', {'cand-4'})
    w.run(1)
    assert(entry(sid).starts == 0 and entry(sid).tried == 0, 'the attempt is not consumed')
    -- The other settlement is not starved while this one waits.
    local others = #w.started
    w.run(5)
    if w.active then w.finish('failed', 'bounded_no_route', 'none') end
    -- It is tried again with the same exit after the wait, and the wait grows.
    local before = #w.started
    w.run(60)
    local again
    for i = before + 1, #w.started do
        if w.started[i].settlement_id == sid then again = w.started[i] end
    end
    assert(again and again.exit_id == exit_id, 'the same exit was tried again')
end)

test('a failure with no town site consumes the attempt as before', function()
    local w = world(); at(w, 'p', 0, 0); w.make(); w.run(2)
    w.towns = {town('auto:3:0', 200, 0, {'+x'})}; w.run(15)
    local first = assert(w.active)
    w.finish('failed', 'bounded_no_route', 'none'); w.run(1)
    local e = w.auto:status().pending_list[1]
    assert(e == nil or e.starts == 1 and e.tried == 1)
end)

test('collects its own result while another operation is active', function()
    local w = world(); at(w, 'p', 0, 0); w.make(); w.run(2)
    w.towns = {town('auto:3:0', 200, 0, {'+x'})}; w.run(15)
    assert(w.active and w.active.settlement_id == 'auto:3:0')
    local first = w.active.op_id
    w.finish('cancelled')
    w.active = {op_id = 'manual/op', settlement_id = 'auto:3:0', exit_id = 'other', state = 'planning'}
    w.state['auto:3:0'] = w.active
    w.run(2)
    local st = w.auto:status()
    assert(st.last and st.last.op_id == first and st.last.state == 'cancelled', tostring(st.last and st.last.state))
    assert(st.pending == 0 and w.active.op_id == 'manual/op')
end)

test('seeding does not backfill existing towns, however they are first met', function()
    local w = world()
    w.towns = {town('auto:0:0', 0, 0), town('auto:5:0', 300, 0), town('auto:90:0', 3000, 0)}
    at(w, 'p', 0, 0)
    w.make(); w.run(25)
    local st = w.auto:status()
    assert(st.enabled and st.seen == 2 and st.pending == 0 and #w.started == 0, 'seeded without roads')
    -- A town far away that no poll has covered is baseline when first met, not new.
    at(w, 'p', 2900, 0)
    w.run(25)
    st = w.auto:status()
    assert(st.seen == 3 and st.pending == 0 and #w.started == 0, 'unvisited existing town is baseline')
    w.run(60)
    assert(#w.started == 0)
end)

test('a town completing in observed land is new and builds one road per cardinal direction sequentially', function()
    local w = world()
    w.towns = {town('auto:0:0', 0, 0)}
    at(w, 'p', 0, 0)
    w.make(); w.run(25)
    w.towns[#w.towns+1] = town('auto:3:0', 200, 0, {'+x', '-x', '+z', 'minor'})
    w.run(25)
    local st = w.auto:status()
    assert(st.accepted == 1 and st.pending == 1 or #w.started == 1, 'accepted')
    w.run(3)
    assert(#w.started == 1 and w.started[1].settlement_id == 'auto:3:0' and w.started[1].requester == 'country_roads:auto')
    assert(#w.started[1].candidates >= 1)
    -- Nothing else starts while the first operation holds the slot.
    w.run(20)
    assert(#w.started == 1)
    for i = 1, 3 do w.finish('built'); w.run(3); assert(#w.started == i + 1, #w.started) end
    w.finish('built'); w.run(5)
    -- The postern faces south and serves S: four roads, one per direction, all from distinct exits.
    assert(#w.started == 4, #w.started)
    local seen_exit, seen_dir = {}, {}
    for _, r in ipairs(w.started) do
        assert(not seen_exit[r.exit_id], r.exit_id)
        seen_exit[r.exit_id] = true
        local a = r.policy.assigned
        assert(r.policy.relation == 'aligned')
        seen_dir[a.x..','..a.z] = true
    end
    assert(seen_dir['0,1'] and seen_dir['1,0'] and seen_dir['0,-1'] and seen_dir['-1,0'])
    st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'complete', tostring(st.last and st.last.outcome))
    for _, L in ipairs({'N', 'E', 'S', 'W'}) do assert(st.last.directions[L].status == 'served', L) end
end)

test('partial and failed gates are not retried; the next gate still runs', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 200, 0, {'+x', '-x', '+z'})
    w.run(40)
    assert(#w.started == 1)
    w.finish('failed', 'no_route')           -- zero writes: still "open" in the store, but already tried
    w.run(3)
    assert(#w.started == 2 and w.started[2].exit_id ~= w.started[1].exit_id)
    w.finish('partial'); w.run(3)
    assert(#w.started == 3)
    w.finish('failed', 'survey_failed'); w.run(10)
    assert(#w.started == 3, 'no blind retry of any tried gate')
    assert(w.auto:status().pending == 0)
end)

test('restart keeps accepted work and never repeats a tried gate or re-queues a handled town', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 200, 0, {'+x', '-x'})
    w.busy = true                                  -- the slot is taken, so the work stays pending
    w.run(25)
    assert(w.auto:status().pending == 1 and #w.started == 0)
    -- Restart: fresh module, same storage, no player online yet.
    w.players = {}
    w.busy = false
    w.make(); w.run(40)
    assert(w.auto:status().pending == 1 and #w.started == 0, 'offline: nothing starts')
    at(w, 'p', 150, 0)   -- accepted while the slot was busy, so it waits for a player within 128
    w.run(5)
    assert(#w.started == 1)
    local first = w.started[1].exit_id
    -- Restart in the middle of the operation: the interrupted gate is tried, not repeated.
    w.active = nil; w.build['auto:3:0/'..first] = {state = 'partial'}
    w.make(); w.run(5)
    assert(#w.started == 2 and w.started[2].exit_id ~= first)
    w.finish('built'); w.run(5)
    assert(w.auto:status().pending == 0)
    -- Another restart: the finished town is not queued again.
    w.make(); w.run(60)
    assert(#w.started == 2 and w.auto:status().pending == 0)
end)

test('duplicate observations of one completion queue it once', function()
    local w = world()
    w.towns = {}
    at(w, 'a', 0, 0); at(w, 'b', 10, 10)
    w.make(); w.run(15)
    w.busy = true
    w.towns[1] = town('auto:3:0', 150, 0)
    w.run(60)
    local st = w.auto:status()
    assert(st.pending == 1 and st.accepted == 1)
end)

test('polling and the pending list are bounded', function()
    local w = world()
    w.towns = {}
    for i = 1, 10 do at(w, 'p'..i, i, 0) end
    w.make(); w.run(15)
    local before = w.scans
    w.run(10)
    assert(w.scans - before <= 2 * 2, 'at most POLL_PLAYERS per round: '..(w.scans - before))
    -- More new towns than the pending bound: the excess stays unseen, nothing is lost silently.
    w.busy = true
    for i = 1, auto.MAX_PENDING + 4 do w.towns[#w.towns+1] = town('auto:'..i..':0', 20 * i, 100) end
    w.run(200)
    local st = w.auto:status()
    assert(st.pending == auto.MAX_PENDING and st.deferred_full > 0)
    assert(st.seen == auto.MAX_PENDING, 'overflow towns are not marked seen')
    -- When capacity returns they are accepted, not forgotten.
    w.busy = false
    for _ = 1, 40 do w.run(30); for _, s in ipairs(w.started) do end; if w.active then w.finish('built') end end
    assert(w.auto:status().seen >= auto.MAX_PENDING + 1)
end)

test('disabled setting does nothing and clears the floor', function()
    local w = world()
    w.towns = {town('auto:0:0', 0, 0)}
    at(w, 'p', 0, 0)
    w.make(); w.run(25)
    assert(w.auto:status().completion_floor == 1)
    w.make({enabled = false}); w.run(25)
    local st = w.auto:status()
    assert(not st.enabled and st.cells == 0 and #w.started == 0)
    local scans = w.scans
    w.towns[#w.towns+1] = town('auto:3:0', 100, 0)
    w.run(60)
    assert(w.scans == scans and #w.started == 0)
    -- Re-enabled: the town completed while off is baseline, not new.
    w.make(); w.run(30)
    assert(w.auto:status().pending == 0 and #w.started == 0 and w.auto:status().seen == 2)
end)

test('administrative pause stops work and persists', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    assert(w.auto:set_paused(true))
    w.towns[1] = town('auto:3:0', 100, 0)
    w.run(40)
    assert(not w.auto:status().enabled and w.auto:status().pending == 0 and #w.started == 0)
    w.make()
    assert(not w.auto:status().enabled and w.auto:status().paused)
    assert(w.auto:set_paused(false))
    w.run(30)
    assert(w.auto:status().pending == 0 and #w.started == 0, 'a town completed while paused is baseline')
end)

test('no player online means no polling and no work', function()
    local w = world()
    w.towns = {town('auto:0:0', 0, 0)}
    w.make(); w.run(60)
    assert(w.scans == 0 and w.auto:status().seen == 0)
end)

test('road-caused towns wait for a player near the town', function()
    local w = world()
    w.towns = {town('auto:0:0', 0, 0, {'+x'})}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[#w.towns+1] = town('auto:3:0', 200, 0, {'+x'})
    w.run(25)
    assert(#w.started == 1)
    -- While the first operation runs, another town appears in observed land.
    w.towns[#w.towns+1] = town('auto:4:0', 400, 0, {'+x'})
    w.run(15)
    w.finish('built')
    w.run(10)
    local st = w.auto:status()
    assert(#w.started == 1 and st.pending == 1 and st.pending_list[1].chained, 'deferred, not started')
    at(w, 'p', 300, 0)                           -- still 100 away from auto:4:0 -> within 128
    w.run(5)
    assert(#w.started == 2 and w.started[2].settlement_id == 'auto:4:0')
end)

test('towns outage fails closed and recovers', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 100, 0, {'+x'})
    w.unavailable = true
    w.run(60)
    local st = w.auto:status()
    assert(st.pending == 0 and st.last_error.code == 'towns_unavailable')
    w.unavailable = false
    w.run(25)
    assert(w.auto:status().accepted == 1 and #w.started == 1)
end)

test('transient start failures back off and are bounded; refusals mark the gate tried', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 100, 0, {'+x', '-x'})
    w.fail_start = 'storage_failed'
    w.run(25)
    assert(#w.started == 0 and w.auto:status().last_error.code == 'storage_failed')
    w.run(auto.RETRY_DELAY * (auto.MAX_TRANSIENT + 3))
    st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'failed' and #w.started == 0)
    -- A per-gate refusal keeps that gate tried, and the next gate is attempted.
    local w2 = world()
    w2.towns = {}
    at(w2, 'p', 0, 0)
    w2.make(); w2.run(15)
    w2.towns[1] = town('auto:3:0', 100, 0, {'+x', '-x'})
    w2.fail_start = 'already_reserved'
    w2.run(30)
    assert(w2.auto:status().pending == 0 and #w2.started == 0)
end)

test('an administrator cancel stops the settlement', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 100, 0, {'+x', '-x', '+z'})
    w.run(30)
    assert(#w.started == 1)
    w.finish('cancelled', 'cancelled'); w.run(10)
    assert(#w.started == 1 and w.auto:status().pending == 0 and w.auto:status().last.outcome == 'cancelled')
end)

test('unreadable stored state fails closed and is not overwritten', function()
    local s = storage()
    s.data[auto.KEY] = 'return {oops'
    local w = world({storage = s})
    w.towns = {town('auto:0:0', 0, 0)}
    at(w, 'p', 0, 0)
    w.make(); w.run(60)
    local st = w.auto:status()
    assert(not st.enabled and st.unreadable and w.scans == 0 and s.data[auto.KEY] == 'return {oops')
    assert(not w.auto:set_paused(true))
end)

test('the admin command shows state and pauses', function()
    local commands = dofile('src/commands.lua')
    local w = world()
    w.towns = {town('auto:0:0', 0, 0)}
    at(w, 'p', 0, 0)
    w.make(); w.run(25)
    local registered = {}
    local engine = {register_chatcommand = function(name, d) registered[name] = d end}
    local surface = {player_feet = function() return {x = 0, y = 0, z = 0} end}
    assert(commands.register(engine, {status = function() return {state = 'idle'} end}, surface, nil,
        {service = w.service, towns = w.towns_api, policy = policy, seed = function() return '1' end, auto = w.auto}))
    local cmd = assert(registered.roads_outward_auto)
    local ok, text = cmd.func('admin', '')
    assert(ok and text:find('enabled', 1, true) and text:find('Seen 1/4096', 1, true), text)
    ok, text = cmd.func('admin', 'off')
    assert(ok and text:find('paused by an administrator', 1, true), text)
    ok, text = cmd.func('admin', 'on')
    assert(ok and text:find(': enabled', 1, true), text)
    ok = cmd.func('admin', 'bogus')
    assert(not ok)
end)

test('the admin summary lists the last settlement\'s per-direction results', function()
    local commands = dofile('src/commands.lua')
    local text = commands.auto_summary({setting = true, enabled = true, last = {settlement_id = 'auto:1:1', outcome = 'complete',
        directions = {
            N = {status = 'served', code = 'served', exit_id = '+z:1:2', relation = 'aligned', attempts = 1},
            E = {status = 'unavailable', code = 'attempts_exhausted', reason = 'E has used 2 attempts', attempts = 2},
            S = {status = 'unavailable', code = 'no_exit_for_direction', reason = 'no open supported exit', attempts = 1}}}})
    assert(text:find('N: served by +z:1:2 (aligned), 1 attempt(s)', 1, true), text)
    assert(text:find('E: unavailable [attempts_exhausted], 2 attempt(s) - E has used 2 attempts', 1, true), text)
    assert(text:find('S: unavailable [no_exit_for_direction]', 1, true), text)
    assert(not text:find('W:', 1, true), text)
end)

test('a failed save in accept rolls back and the town is found again', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 100, 0, {'+x'})
    w.busy = true
    w.store.fail = true
    w.run(25)
    local st = w.auto:status()
    assert(st.pending == 0 and st.seen == 0 and st.last_error.code == 'storage_failed', st.seen)
    w.store.fail = false
    w.run(25)
    assert(w.auto:status().pending == 1 and w.auto:status().seen == 1)
end)

test('a different operation id in the slot is reported unknown and does not stop the town', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 100, 0, {'+x', '-x'})
    w.run(30)
    assert(#w.started == 1)
    local op = w.active
    w.active = nil
    w.state['auto:3:0'] = {op_id = 'auto:3:0/other', state = 'built'}
    w.run(2)
    assert(w.auto:status().last.state == 'unknown')
    w.run(3)
    assert(#w.started == 2 and w.started[2].exit_id ~= op.exit_id)
end)

test('towns first seen during or after manual or growth jobs wait for a nearby player', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.busy = true                                  -- a manual plan or growth cycle holds the slot
    w.towns[1] = town('auto:3:0', 300, 0, {'+x'})
    w.run(15)
    w.busy = false
    w.run(auto.QUIET - 60)                         -- still inside the window after release
    w.towns[2] = town('auto:4:0', -300, 0, {'+x'})
    w.run(30)
    local st = w.auto:status()
    assert(st.pending == 2 and #w.started == 0, st.pending)
    assert(st.pending_list[1].chained and st.pending_list[2].chained)
    at(w, 'p', 250, 0)                             -- within 128 of the first only
    w.run(5)
    assert(#w.started == 1 and w.started[1].settlement_id == 'auto:3:0')
    w.finish('built'); w.run(10)
    assert(#w.started == 1, 'the second stays waiting')
    -- Long after the last job, a new town is an ordinary one (512 nodes).
    w.towns[3] = town('auto:5:0', 450, 0, {'+x'})
    w.run(auto.QUIET + 60)
    w.towns[4] = town('auto:6:0', 400, 100, {'+x'})
    w.run(30)
    local found
    for _, e in ipairs(w.auto:status().pending_list) do if e.settlement_id == 'auto:6:0' then found = e end end
    assert(found and not found.chained, 'a town seen long after the last job is accepted unchained')
end)

test('blocked gates wait and retry; they are not reported complete', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 100, 0, {'+x'})
    w.claimed = {}
    for _, e in ipairs(w.towns[1].exits) do w.claimed['auto:3:0/'..e.id] = true end
    w.run(30)
    local st = w.auto:status()
    assert(st.pending == 1 and st.last_error.code == 'blocked' and #w.started == 0)
    w.claimed = nil
    w.run(auto.RETRY_DELAY + 5)
    assert(#w.started == 1)
    w.finish('built'); w.run(5)
    assert(w.auto:status().last.outcome == 'complete')
    -- A gate that stays blocked is abandoned after the bounded retries and said so.
    local w2 = world()
    w2.towns = {}
    at(w2, 'p', 0, 0)
    w2.make(); w2.run(15)
    w2.towns[1] = town('auto:3:0', 100, 0, {'+x'})
    w2.claimed = {}
    for _, e in ipairs(w2.towns[1].exits) do w2.claimed['auto:3:0/'..e.id] = true end
    w2.run(auto.RETRY_DELAY * (auto.MAX_TRANSIENT + 3))
    assert(w2.auto:status().pending == 0 and w2.auto:status().last.outcome == 'blocked')
end)

test('a cancel whose save fails keeps the town stopped and finishes later', function()
    local w = world()
    w.towns = {}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    w.towns[1] = town('auto:3:0', 100, 0, {'+x', '-x', '+z'})
    w.run(30)
    assert(#w.started == 1)
    w.store.fail = true
    w.finish('cancelled', 'cancelled'); w.run(3)
    assert(w.auto:status().pending == 1 and #w.started == 1, 'no further gate while unsaved')
    w.run(auto.RETRY_DELAY + 3)
    assert(#w.started == 1)
    w.store.fail = false
    w.run(auto.RETRY_DELAY + 3)
    assert(#w.started == 1 and w.auto:status().pending == 0 and w.auto:status().last.outcome == 'cancelled')
    w.make(); w.run(60)
    assert(#w.started == 1 and w.auto:status().pending == 0, 'stays cancelled across restart')
end)

test('completion before first poll is eligible and existing unsequenced towns are baseline', function()
    local w = world()
    w.towns = {town('old', 10, 0)}
    w.make()
    w.towns[1].completion_seq = nil -- legacy record does not contribute to the contract
    w.towns[#w.towns + 1] = town('new', 200, 0, {'+x'})
    at(w, 'p', 0, 0); w.run(15)
    assert(w.auto:status().accepted == 1 and #w.started == 1)
    assert(w.started[1].settlement_id == 'new')
end)

test('restart retains floor and chains completions first discovered after restart', function()
    local w = world(); w.make()
    w.towns[1] = town('new', 300, 0, {'+x'})
    w.make(); at(w, 'p', 0, 0); w.run(15)
    local st = w.auto:status()
    assert(st.completion_floor == 0 and st.pending == 1 and st.pending_list[1].chained and #w.started == 0)
    at(w, 'p', 200, 0); w.run(5)
    assert(#w.started == 1)
end)

test('head rollback and unsupported API halt detection and work', function()
    local w = world(); w.make(); at(w, 'p', 0, 0)
    w.towns[1] = town('new', 200, 0, {'+x'})
    w.busy = true; w.run(15); assert(w.auto:status().pending == 1)
    local normal = w.towns_api.completion_head
    w.towns_api.completion_head = function() return 0 end
    w.busy = false; w.run(15)
    assert(#w.started == 0 and w.auto:status().last_error.code == 'towns_head_rollback')
    w.towns_api.completion_head = function() return nil, {code='towns_unsupported', reason='missing completion_head'} end
    w.run(2); assert(#w.started == 0 and w.auto:status().last_error.code == 'towns_unsupported')
    at(w, 'p', 150, 0); w.towns_api.completion_head = normal; w.run(2); assert(#w.started == 1)
end)

test('floor save failure cannot classify or start towns', function()
    local w = world(); w.store.fail = true; w.make()
    w.towns[1] = town('new', 100, 0); at(w, 'p', 0, 0); w.run(15)
    assert(not w.auto:status().enabled and #w.started == 0 and w.scans == 0)
    w.store.fail = false; w.run(15)
    assert(w.auto:status().completion_floor == 1 and #w.started == 0)
end)

test('invalid sequence pauses work until a valid scan', function()
    local w = world(); w.make(); at(w, 'p', 0, 0)
    w.towns[1] = town('bad', 100, 0); w.towns[1].completion_seq = 999
    w.run(15); assert(not w.auto:status().enabled and #w.started == 0)
    w.towns[1].completion_seq = 1; w.run(15)
    assert(w.auto:status().enabled and #w.started == 1)
end)

test('legacy state migrates at the current head and preserves pending and seen', function()
    local w = world(); w.make()
    local old = deserialize(w.store.data[auto.KEY])
    old.floor, old.head = nil, nil
    old.seen = {'previous'}
    w.store.data[auto.KEY] = serialize(old)
    w.towns[1] = town('preexisting', 100, 0)
    w.make(); at(w, 'p', 0, 0); w.run(15)
    assert(w.auto:status().completion_floor == 1 and w.auto:status().seen == 2 and #w.started == 0)
end)

test('seen cap leaves eligible towns unconsumed', function()
    local limit = auto.MAX_SEEN; auto.MAX_SEEN = 1
    local ok, why = pcall(function()
        local w = world(); w.make(); w.busy = true; at(w, 'p', 0, 0)
        w.towns = {town('one', 50, 0), town('two', 100, 0)}
        w.run(25)
        assert(w.auto:status().seen == 1 and w.auto:status().pending == 1 and w.auto:status().deferred_full > 0)
    end)
    auto.MAX_SEEN = limit; assert(ok, why)
end)

test('invalid sequence in either player scan blocks work for the entire round', function()
    local w = world(); w.make(); w.busy = true
    at(w, 'a', 0, 0); at(w, 'b', 2000, 0)
    w.towns[1] = town('pending', 100, 0, {'+x'}); w.run(15)
    assert(w.auto:status().pending == 1)
    w.towns[2] = town('bad', 200, 0); w.towns[2].completion_seq = 999
    w.run(15); w.busy = false; w.run(3)
    assert(not w.auto:status().enabled and #w.started == 0 and w.auto:status().last_error.code == 'towns_invalid_sequence')
    w.towns[2].completion_seq = 2; w.run(15)
    assert(w.auto:status().enabled and #w.started == 1)
end)

test('delayed discovery retains busy-period guard after quiet window and restart', function()
    local w = world(); w.make(); w.busy = true
    w.towns[1] = town('delayed', 300, 0, {'+x'}); w.run(5)
    w.busy = false; w.run(auto.QUIET + 10)
    w.make(); at(w, 'p', 0, 0); w.run(15)
    assert(w.auto:status().pending == 1 and w.auto:status().pending_list[1].chained and #w.started == 0)
    at(w, 'p', 200, 0); w.run(5); assert(#w.started == 1)
end)

test('capacity deferral retains busy-period guard after quiet window', function()
    local old = auto.MAX_PENDING; auto.MAX_PENDING = 1
    local ok, why = pcall(function()
        local w = world(); w.make(); w.busy = true; at(w, 'p', 0, 0)
        w.towns = {town('first', 50, 0), town('later', 300, 0, {'+x'})}; w.run(15)
        assert(w.auto:status().pending == 1 and w.auto:status().deferred_full > 0)
        w.busy = false; w.run(auto.QUIET + 20)
        if w.active then w.finish('built') end
        w.run(10); if w.active then w.finish('built') end
        w.run(20)
        local st = w.auto:status(); assert(st.pending == 1 and st.pending_list[1].settlement_id == 'later' and st.pending_list[1].chained)
    end)
    auto.MAX_PENDING = old; assert(ok, why)
end)

test('outage spanning a road job and quiet window conservatively guards later head advance', function()
    local w = world(); w.make(); w.unavailable = true; w.busy = true
    w.towns[1] = town('delayed', 300, 0, {'+x'}); w.run(10)
    w.busy = false; w.run(auto.QUIET + 10)
    w.unavailable = false; at(w, 'p', 0, 0); w.run(15)
    assert(w.auto:status().pending == 1 and w.auto:status().pending_list[1].chained and #w.started == 0)
end)

test('saved busy-period ceiling survives restart even for a later startup head', function()
    local w = world(); w.make(); w.busy = true
    w.towns[1] = town('delayed', 300, 0, {'+x'}); w.run(5)
    local saved = deserialize(w.store.data[auto.KEY]); assert(saved.chain_through == 1)
    w.busy = false; w.make(); w.run(auto.QUIET + 10)
    at(w, 'p', 0, 0); w.run(15)
    assert(w.auto:status().pending_list[1].chained and #w.started == 0)
end)


------------------------------------------------------------ cardinal roads (#74)
-- A town whose exits are listed as {side, source, lateral}: side is '+x', '-x', '+z' or '-z'
-- (the way the exit faces); lateral moves it along the wall.
local SIDES = {['+x'] = {x=1, z=0}, ['-x'] = {x=-1, z=0}, ['+z'] = {x=0, z=1}, ['-z'] = {x=0, z=-1}}
local function ctown(id, cx, cz, specs)
    local exits = {}
    for _, sp in ipairs(specs) do
        local d, lat = SIDES[sp[1]], sp[3] or 0
        local x = cx + d.x * 50 + (d.z ~= 0 and lat or 0)
        local z = cz + d.z * 50 + (d.x ~= 0 and lat or 0)
        exits[#exits+1] = exit_at(d, x, z, sp[2] or 'wall_gatehouse')
    end
    local s = fixture.settlement(id, exits)
    s.center = {x=cx, y=1, z=cz}
    s.reservation = {min={x=cx-40, y=-10, z=cz-40}, max={x=cx+40, y=40, z=cz+40}}
    s.core = {x1=cx-40, z1=cz-40, x2=cx+40, z2=cz+40}; s.structures = {}
    return s
end
local LETTER = {['0,1'] = 'N', ['1,0'] = 'E', ['0,-1'] = 'S', ['-1,0'] = 'W'}
local function letter(r) return LETTER[r.policy.assigned.x..','..r.policy.assigned.z] end
-- A running world with one new town accepted and ready to start.
local function new_world(s, opts)
    local w = world(); w.towns = {}
    at(w, 'p', s.center.x - 20, s.center.z); w.make(); w.run(15)
    for k, v in pairs(opts or {}) do w[k] = v end
    w.towns[1] = s
    w.run(25)
    return w
end
-- Finish every operation as `state` until the settlement completes; returns the started list by direction.
local function drain(w, state, limit)
    for _ = 1, limit or 20 do
        w.run(3)
        if w.active then w.finish(state or 'built') elseif w.auto:status().pending == 0 then break end
    end
    local by = {}
    for _, r in ipairs(w.started) do by[letter(r)] = r end
    return by
end

test('four suitably facing gates serve four directions and a fifth gate stays unused (cap of four)', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+z'}, {'+x'}, {'-z'}, {'-x'}, {'+x', 'wall_gatehouse', 15}}))
    local by = drain(w)
    assert(#w.started == 4, #w.started)
    for _, L in ipairs({'N', 'E', 'S', 'W'}) do assert(by[L] and by[L].policy.relation == 'aligned', L) end
    -- E goes to the gate nearest the centre line, not the extra one.
    assert(by.E.exit_id == '+x:350:0', by.E.exit_id)
    local st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'complete')
end)

test('a town with only minor exits is served from its posterns and openings', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+z', 'wall_postern'}, {'+x', 'wall_opening'}, {'-z', 'wall_postern'}}))
    local by = drain(w)
    assert(#w.started == 3 and by.N and by.E and by.S and not by.W, #w.started)
    local st = w.auto:status()
    assert(st.last.outcome == 'complete' and st.last.directions.W.status == 'unavailable'
        and st.last.directions.W.code == 'no_exit_for_direction', tostring(st.last.directions.W.code))
end)

test('a direction without a facing exit turns outside the town from another gate, after aligned roads', function()
    -- Two east gates; only one can serve E, so the other turns south.
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+z'}, {'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', -30}, {'-x'}}))
    local by = drain(w)
    assert(#w.started == 4, #w.started)
    assert(w.started[4].policy.relation == 'turn' and letter(w.started[4]) == 'S', 'turns are started last')
    assert(w.started[4].exit_id == '+x:350:-30', w.started[4].exit_id)
    assert(by.E.exit_id == '+x:350:0' and by.E.policy.relation == 'aligned')
    -- The turn's targets lie south of the gate's landing, inside the 45-80 degree sector.
    local d = w.started[4].descriptor
    local n = w.started[4].policy.nominal
    for _, c in ipairs(w.started[4].candidates) do assert(c.z < n.z and c.x > n.x, 'candidate south and east') end
    assert(w.auto:status().last.directions.S.relation == 'turn')
end)

test('insufficient and unusable exits are reported with reasons, never claimed as served', function()
    -- No exits at all: complete immediately, every direction explained.
    local w = new_world(ctown('auto:9:9', 300, 0, {}))
    w.run(5)
    local st = w.auto:status()
    assert(#w.started == 0 and st.pending == 0 and st.last.outcome == 'complete')
    for _, L in ipairs({'N', 'E', 'S', 'W'}) do
        local d = st.last.directions[L]
        assert(d.status == 'unavailable' and d.code == 'no_exit_for_direction' and d.reason, L)
    end
    -- An unrecognised exit source is unsupported and not used.
    local w2 = new_world(ctown('auto:9:9', 300, 0, {{'+x', 'mystery'}}))
    w2.run(5)
    assert(#w2.started == 0 and w2.auto:status().last.directions.E.code == 'no_exit_for_direction')
    -- One east gate: E is served; W is opposite, N and S have no further exit.
    local w3 = new_world(ctown('auto:9:9', 300, 0, {{'+x'}}))
    drain(w3)
    assert(#w3.started == 1)
    local last = w3.auto:status().last
    assert(last.outcome == 'complete' and last.directions.E.status == 'served')
    for _, L in ipairs({'N', 'S', 'W'}) do
        assert(last.directions[L].status == 'unavailable' and last.directions[L].code == 'no_exit_for_direction', L)
    end
end)

test('a direction already served by an existing road is not started again', function()
    local s = ctown('auto:9:9', 300, 0, {{'+z'}, {'+x'}, {'-x'}})
    local w = new_world(s, {busy = true})
    -- A manual road already built from the north gate (assigned N).
    w.build['auto:9:9/+z:300:50'] = {op_id = 'auto:9:9/manual', settlement_id = 'auto:9:9', exit_id = '+z:300:50',
        state = 'built', writes = 'some', assigned = {x=0, z=1}}
    w.busy = false
    local by = drain(w)
    assert(#w.started == 2 and by.E and by.W and not by.N, #w.started)
    assert(w.auto:status().last.directions.N.status == 'served')
end)

test('an exit claimed elsewhere is waited on, bounded, then reported blocked; other directions proceed', function()
    local s = ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}})
    local w = new_world(s, {claimed = {['auto:9:9/-x:250:0'] = true}})   -- an incoming growth road holds the west gate
    assert(#w.started == 1 and w.started[1].exit_id == '+x:350:0')
    w.finish('built')
    w.run(3)
    local st = w.auto:status()
    assert(#w.started == 1 and st.pending == 1 and st.last_error.code == 'blocked', 'waits, not complete')
    w.claimed = nil
    w.run(auto.RETRY_DELAY + 3)
    assert(#w.started == 2 and w.started[2].exit_id == '-x:250:0')
    -- The claim never clears: abandoned as blocked.
    local w2 = new_world(ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}}), {claimed = {['auto:9:9/-x:250:0'] = true}})
    w2.finish('built')
    w2.run(auto.RETRY_DELAY * (auto.MAX_TRANSIENT + 3))
    st = w2.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'blocked' and st.last.directions.E.status == 'served'
        and st.last.directions.W.code == 'blocked' and st.last.exit_id == '-x:250:0', tostring(st.last.outcome))
    assert(#w2.started == 1)
end)

test('another operation holding the shared slot delays work without spending an attempt', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}}), {busy = true})
    w.run(40)
    assert(#w.started == 0 and w.auto:status().pending == 1)
    local saved = deserialize(w.store.data[auto.KEY])
    assert(next(saved.pending[1].dirs) == nil)
    w.busy = false; w.run(3)
    assert(#w.started == 1)
end)

-- Finish each started operation in turn with states[i] (then `default`) until the settlement is done.
local function finish_in_order(w, states, default, limit)
    local i = 0
    for _ = 1, limit or 40 do
        w.run(3)
        if w.active then i = i + 1; w.finish(states[i] or default)
        elseif w.auto:status().pending == 0 then break end
    end
end
local function starts_for(w, L)
    local ids, n = {}, 0
    for _, r in ipairs(w.started) do
        if letter(r) == L then n = n + 1; ids[r.exit_id] = true end
    end
    return n, ids
end
local FIVE_EAST = {{'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', 12}, {'+x', 'wall_gatehouse', -12},
    {'+x', 'wall_gatehouse', 24}, {'+x', 'wall_gatehouse', -24}}

test('a direction stops after four no-write failures; the fifth exit is not used for it', function()
    local w = new_world(ctown('auto:9:9', 300, 0, FIVE_EAST))
    finish_in_order(w, {}, 'failed', 40)
    -- Every attempt fails, so E uses its four best exits (nearest the centre line) and no more.
    local n, ids = starts_for(w, 'E')
    assert(n == 4 and next(ids) ~= nil, n)
    local st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'complete')
    assert(st.last.directions.E.code == 'attempts_exhausted' and st.last.directions.E.status == 'unavailable',
        tostring(st.last.directions.E.code))
    -- No exit is ever started twice.
    local seen = {}
    for _, r in ipairs(w.started) do assert(not seen[r.exit_id]); seen[r.exit_id] = true end
end)

test('a direction succeeds on its third exit after two no-write failures', function()
    local w = new_world(ctown('auto:9:9', 300, 0, FIVE_EAST), {busy = true})
    w.busy = false
    finish_in_order(w, {'failed', 'failed', 'built'}, 'built')
    local n = starts_for(w, 'E')
    assert(n == 3, n)
    local st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'complete' and st.last.directions.E.status == 'served',
        tostring(st.last.directions.E and st.last.directions.E.code))
end)

test('a direction succeeds on its fourth exit after three no-write failures', function()
    local w = new_world(ctown('auto:9:9', 300, 0, FIVE_EAST), {busy = true})
    w.busy = false
    finish_in_order(w, {'failed', 'failed', 'failed', 'built'}, 'built')
    local n = starts_for(w, 'E')
    assert(n == 4, n)
    local st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'complete' and st.last.directions.E.status == 'served',
        tostring(st.last.directions.E and st.last.directions.E.code))
end)

test('four directions each use all four attempts and the 16-start cap does not cut them short', function()
    local specs = {}
    for _, face in ipairs({'+x', '-x', '+z', '-z'}) do
        for _, lat in ipairs({0, 12, -12, 24}) do specs[#specs+1] = {face, 'wall_gatehouse', lat} end
    end
    local w = new_world(ctown('auto:9:9', 300, 0, specs))
    finish_in_order(w, {}, 'failed', 80)
    assert(#w.started == 16, #w.started)
    for _, L in ipairs({'N', 'E', 'S', 'W'}) do
        assert(starts_for(w, L) == 4, L)
    end
    local st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'complete', tostring(st.last.outcome))
    for _, L in ipairs({'N', 'E', 'S', 'W'}) do
        assert(st.last.directions[L].code == 'attempts_exhausted', L)
    end
end)

test('state saved with two attempts under the old cap still loads and takes its third attempt', function()
    local w = new_world(ctown('auto:9:9', 300, 0, FIVE_EAST), {busy = true})
    local doc = deserialize(w.store.data[auto.KEY])
    assert(#doc.pending == 1)
    -- As the previous version saved it: two east attempts used, two exits tried, two starts.
    doc.pending[1].starts = 2
    doc.pending[1].tried = {['+x:350:0'] = true, ['+x:350:12'] = true}
    doc.pending[1].dirs = {E = {attempts = 2, last_exit = '+x:350:12', outcome = 'failed', code = 'bounded_no_route'}}
    w.store.data[auto.KEY] = serialize(doc)
    w.busy = false
    w.make(); w.run(3)
    assert(not w.auto:status().unreadable, 'old state is not rejected')
    assert(#w.started == 1 and letter(w.started[1]) == 'E' and not doc.pending[1].tried[w.started[1].exit_id],
        'the third east attempt uses an untried exit')
    local saved = deserialize(w.store.data[auto.KEY]).pending[1]
    assert(saved.dirs.E.attempts == 3 and saved.starts == 3)
end)

test('the attempt and the exit are saved before the road starts', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}}), {busy = true})
    w.busy = false
    local original, snapshot = w.service.start, nil
    w.service.start = function(self, request)
        local doc = deserialize(w.store.data[auto.KEY])
        snapshot = doc.pending[1]
        assert(snapshot.tried[request.exit_id] and snapshot.starts == 1)
        local d = snapshot.dirs[LETTER[request.policy.assigned.x..','..request.policy.assigned.z]]
        assert(d and d.attempts == 1 and d.last_exit == request.exit_id and d.outcome == 'started')
        return original(self, request)
    end
    w.run(3)
    assert(snapshot and #w.started == 1)
    w.finish('built'); w.run(3)
    local st = w.auto:status()
    local d = deserialize(w.store.data[auto.KEY]).pending[1].dirs
    assert(d.E.outcome == 'built' or d.W.outcome == 'built')
end)

test('a start refused for an exit keeps the attempt and the exit tried; a transient failure gives both back', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', 12}}), {busy = true})
    w.fail_start = 'already_reserved'; w.busy = false
    w.run(1); w.fail_start = nil; w.busy = true     -- exactly one refused start
    local d = deserialize(w.store.data[auto.KEY]).pending[1]
    assert(d.dirs.E.attempts == 1 and d.dirs.E.outcome == 'refused' and d.dirs.E.code == 'already_reserved')
    w.fail_start = 'busy'; w.busy = false
    w.run(auto.RETRY_DELAY + 3); w.fail_start = nil; w.busy = true
    d = deserialize(w.store.data[auto.KEY]).pending[1]
    assert(d.dirs.E.attempts == 1 and d.starts == 1, 'a transient failure spends nothing')
end)

test('restart mid-operation: no writes earns the fallback, unknown writes are uncertain and never replayed', function()
    local function setup()
        local w = new_world(ctown('auto:9:9', 300, 0, {{'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', 12}, {'-x'}}))
        assert(#w.started == 1 and letter(w.started[1]) == 'E')
        return w, w.started[1]
    end
    -- Writes none (interrupted before construction): the attempt is given back (#243) and the same gate is retried.
    local w, first = setup()
    w.active = nil
    w.build['auto:9:9/'..first.exit_id] = {op_id = 'auto:9:9/op1', settlement_id = 'auto:9:9', exit_id = first.exit_id,
        state = 'interrupted', writes = 'none', assigned = first.policy.assigned}
    w.state['auto:9:9'] = w.build['auto:9:9/'..first.exit_id]
    w.make(); w.run(5)
    assert(#w.started == 2 and w.started[2].exit_id == first.exit_id and letter(w.started[2]) == 'E', 'retry for E')
    w.finish('built'); drain(w)
    assert(w.auto:status().pending == 0)
    local seen = {}
    for _, r in ipairs(w.started) do if letter(r) == 'E' then seen[r.exit_id] = (seen[r.exit_id] or 0) + 1 end end
    assert(seen[first.exit_id] == 2, 'one retry, then the operation is built')
    -- Writes unknown: E is uncertain, final and reported; nothing replays it.
    local w2, first2 = setup()
    w2.active = nil
    w2.build['auto:9:9/'..first2.exit_id] = {op_id = 'auto:9:9/op1', settlement_id = 'auto:9:9', exit_id = first2.exit_id,
        state = 'interrupted', writes = 'unknown', assigned = first2.policy.assigned}
    w2.state['auto:9:9'] = w2.build['auto:9:9/'..first2.exit_id]
    w2.make(); drain(w2)
    local e = 0
    for _, r in ipairs(w2.started) do if letter(r) == 'E' then e = e + 1 end end
    assert(e == 1, 'E is not retried')
    local last = w2.auto:status().last
    assert(last.outcome == 'complete' and last.directions.E.status == 'uncertain' and last.directions.E.exit_id == first2.exit_id)
end)

test('a pending entry saved before cardinal roads has no dirs, keeps its tried set and starts empty', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}, {'+z'}}), {busy = true})
    local doc = deserialize(w.store.data[auto.KEY])
    assert(#doc.pending == 1)
    doc.pending[1].dirs = nil
    doc.pending[1].tried = {['+z:300:50'] = true}
    w.store.data[auto.KEY] = serialize(doc)
    w.busy = false
    w.make(); w.run(3)
    assert(#w.started == 1)
    local by = drain(w)
    assert(#w.started == 2 and by.E and by.W and not by.N, 'the tried north gate is not repeated')
    local st = w.auto:status()
    assert(st.last.outcome == 'complete' and st.last.directions.N.status == 'unavailable')
end)

test('a malformed dirs record makes the stored state unreadable (fails closed)', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x'}}), {busy = true})
    for _, bad in ipairs({'text', {Q = {attempts = 1}}, {N = {attempts = -1}}, {N = {attempts = 1.5}}, {N = {}}, {N = {attempts = 1, code = 5}}}) do
        local doc = deserialize(w.store.data[auto.KEY])
        doc.pending[1].dirs = bad
        w.store.data[auto.KEY] = serialize(doc)
        w.make()
        assert(w.auto:status().unreadable and not w.auto:status().enabled, tostring(bad))
    end
end)

test('an unreadable outward record blocks the settlement, bounded', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x'}}), {unreadable_store = true})
    w.run(auto.RETRY_DELAY * (auto.MAX_TRANSIENT + 3))
    local st = w.auto:status()
    assert(#w.started == 0 and st.pending == 0 and st.last.outcome == 'blocked' and st.last.state == 'unreadable')
end)

test('opposite-direction refusals and no-target exits are skipped, not retried forever', function()
    -- A policy that refuses every assigned exit as opposite: every exit is skipped and the step ends bounded.
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}}), {busy = true})
    local calls = 0
    local wrapped = setmetatable({select = function(input)
        calls = calls + 1
        return nil, {code = 'opposite_direction', reason = 'scripted'}
    end}, {__index = policy})
    w.make({policy = wrapped}); w.busy = false
    w.run(5)
    assert(#w.started == 0 and calls >= 1 and calls <= 64 and w.auto:status().pending == 0, calls)
    assert(w.auto:status().last.outcome == 'complete')
    -- A gate without a usable target spends its attempt and the next step recomputes.
    local w2 = new_world(ctown('auto:9:9', 300, 0, {{'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', 12}}), {busy = true})
    local failing = true
    local flaky = setmetatable({select = function(input)
        if failing then failing = false; return nil, {code = 'no_target', reason = 'scripted', exit_id = input.exit_id} end
        return policy.select(input)
    end}, {__index = policy})
    w2.make({policy = flaky}); w2.busy = false
    w2.run(5)
    assert(#w2.started == 1 and letter(w2.started[1]) == 'E')
    local d = w2.auto:status().pending_list[1].directions
    assert(d.E.attempts == 2, d.E.attempts)
end)

test('real Towns settlements get one road per direction where their exits allow', function()
    local real = dofile('tests/towns_real_settlements.lua')
    local expect = {['auto:1:-1'] = 4, ['auto:1:-2'] = 3, ['auto:-2:-2'] = 4}
    for _, rec in ipairs(real) do
        local s = copy(rec)
        s.reservation = s.reservation or {min={x=s.core.x1, y=-10, z=s.core.z1}, max={x=s.core.x2, y=40, z=s.core.z2}}
        local w = new_world(s)
        local by = drain(w)
        local n = 0
        for _ in pairs(by) do n = n + 1 end
        assert(#w.started == expect[s.id] and n == #w.started, s.id..': '..#w.started)
        local seen = {}
        for _, r in ipairs(w.started) do assert(not seen[r.exit_id]); seen[r.exit_id] = true end
        local last = w.auto:status().last
        assert(last.outcome == 'complete', s.id..' '..tostring(last.outcome))
        for _, L in ipairs({'N', 'E', 'S', 'W'}) do
            local d = last.directions[L]
            assert(d.status == 'served' or (d.status == 'unavailable' and d.reason), s.id..' '..L)
        end
    end
end)

-- ---------------------------------------------------------------------------
-- Restart recovery and outcome logging (#243)
-- ---------------------------------------------------------------------------
local function logging(w)
    w.logs = {}
    return function(level, message) w.logs[#w.logs+1] = level..': '..message end
end
local function logged(w, needle)
    local n = 0
    for _, line in ipairs(w.logs) do if line:find(needle, 1, true) then n = n + 1 end end
    return n
end
-- The restart as the store leaves it: the live operation becomes `state`/`writes` and the auto worker is new.
-- When `forget` is set the operation never reached the store (the crash came before its record was saved).
local function restart_as(w, state, writes, forget)
    local op = w.active
    w.active = nil
    if op and forget then
        w.state[op.settlement_id] = nil
    elseif op then
        op.active = false; op.state = state; op.writes = writes
        op.error = {code = 'interrupted', reason = 'restart'}
        w.build[op.settlement_id..'/'..op.exit_id] = op
        w.state[op.settlement_id] = op
    end
    w.make({log = logging(w)})
    return op
end
local function saved_entry(w) return deserialize(w.store.data[auto.KEY]).pending[1] end
local function gates() return ctown('auto:9:9', 300, 0, {{'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', 12}, {'-x'}}) end

test('an interrupted attempt with no writes is given back and the same exit runs again', function()
    -- The record is the same whether a clean shutdown or a hard crash ended the survey, search or wait.
    local w = new_world(gates())
    assert(#w.started == 1 and letter(w.started[1]) == 'E')
    local first = w.started[1]
    restart_as(w, 'interrupted', 'none')
    local snapshot
    local original = w.service.start
    w.service.start = function(self, request)
        local entry = saved_entry(w)
        snapshot = {restarts = entry.restarts, tried = entry.tried[request.exit_id], attempts = entry.dirs.E.attempts}
        return original(self, request)
    end
    w.run(1)
    local e = saved_entry(w)
    assert(e.restarts == 1 and not e.tried[first.exit_id] and e.dirs.E.attempts == 0 and e.starts == 0, 'given back and saved')
    assert(#w.started == 1, 'the retry waits for the next step')
    w.run(4)
    assert(#w.started == 2 and w.started[2].exit_id == first.exit_id)
    -- The retry count was already durable when the retry started; the attempt counts again.
    assert(snapshot and snapshot.restarts == 1 and snapshot.tried == true and snapshot.attempts == 1)
    assert(logged(w, 'side E exit '..first.exit_id..': interrupted') == 1)
end)

test('retries after restarts are bounded by a saved count, then the fallback gate is used', function()
    local w = new_world(gates())
    local first = w.started[1]
    for n = 1, auto.MAX_RESTARTS do
        restart_as(w, 'interrupted', 'none')
        w.run(4)
        assert(w.started[#w.started].exit_id == first.exit_id and saved_entry(w).restarts == n, n)
    end
    assert(#w.started == auto.MAX_RESTARTS + 1)
    restart_as(w, 'interrupted', 'none')
    w.run(4)
    local e = saved_entry(w)
    assert(e.restarts == auto.MAX_RESTARTS and e.tried[first.exit_id] and e.dirs.E.attempts == 2, 'spent: not given back again')
    local last = w.started[#w.started]
    assert(last.exit_id ~= first.exit_id and letter(last) == 'E', 'the other east gate is the fallback')
    assert(logged(w, 'retry limit of '..auto.MAX_RESTARTS..' is reached') == 1)
    -- The saved count survives another restart.
    w.make({log = logging(w)}); assert(saved_entry(w).restarts == auto.MAX_RESTARTS)
end)

test('interruptions that may have written, or that finished unseen, are not given back', function()
    for _, writes in ipairs({'unknown', 'some'}) do
        local w = new_world(gates())
        local first = w.started[1]
        restart_as(w, 'interrupted', writes)
        w.run(3)
        local e = saved_entry(w)
        assert(e.tried[first.exit_id] and e.restarts == nil and e.dirs.E.outcome == 'interrupted' and e.dirs.E.attempts == 1, writes)
        assert(logged(w, 'writes '..writes..'; the exit stays reserved') == 1, writes)
        for i, r in ipairs(w.started) do assert(i == 1 or r.exit_id ~= first.exit_id, 'never replayed') end
    end
    -- It failed (no writes) before the restart but nobody collected it: that attempt stays spent.
    local w3 = new_world(gates())
    local f3 = w3.started[1]
    local op = restart_as(w3, 'failed', 'none'); op.error = {code = 'bounded_no_route', reason = 'no route'}
    w3.run(1)
    local e3 = saved_entry(w3)
    assert(e3.tried[f3.exit_id] and e3.restarts == nil and e3.dirs.E.outcome == 'failed' and e3.dirs.E.code == 'bounded_no_route')
    assert(logged(w3, 'exit '..f3.exit_id..': failed (bounded_no_route: no route)') == 1)
end)

test('an attempt whose operation record was never saved is given back', function()
    local w = new_world(gates())
    local first = w.started[1]
    restart_as(w, nil, nil, true)
    w.run(4)
    assert(#w.started == 2 and w.started[2].exit_id == first.exit_id and saved_entry(w).restarts == 1)
end)

test('documents saved before restart recovery still load and recover', function()
    local w = new_world(gates())
    local first = w.started[1]
    assert(saved_entry(w).restarts == nil)
    -- As an old world has it: dirs still say "started" and the operation was interrupted with no writes.
    restart_as(w, 'interrupted', 'none')
    assert(not w.auto:status().unreadable)
    w.run(4)
    assert(#w.started == 2 and w.started[2].exit_id == first.exit_id)
    -- A malformed count fails closed like the rest of the document.
    for _, bad in ipairs({'x', -1, 1.5, auto.MAX_RESTARTS + 1}) do
        local d = deserialize(w.store.data[auto.KEY])
        d.pending[1].restarts = bad
        w.store.data[auto.KEY] = serialize(d)
        w.make()
        assert(w.auto:status().unreadable, tostring(bad))
    end
end)

test('a failed save while giving back leaves the attempt as it was and tries again later', function()
    local w = new_world(gates())
    local first = w.started[1]
    restart_as(w, 'interrupted', 'none')
    local set = w.store.set
    w.store.set = function() error('disk full') end
    w.run(3)
    assert(#w.started == 1 and saved_entry(w).dirs.E.outcome == 'started')
    w.store.set = set
    w.run(auto.RETRY_DELAY + 5)
    assert(#w.started == 2 and w.started[2].exit_id == first.exit_id)
end)

test('every automatic road logs one line with settlement, side, exit, outcome and reason', function()
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}, {'+z'}, {'-z'}}), {busy = true})
    w.make({log = logging(w)}); w.busy = false
    w.run(3)
    local seen = {}
    for _, step in ipairs({{'built'}, {'failed', 'bounded_no_route'}, {'partial', 'partial_build'}, {'cancelled', 'cancelled'}}) do
        assert(w.active, step[1])
        local r = w.started[#w.started]
        w.finish(step[1], step[2], nil)
        if step[2] then w.build[r.settlement_id..'/'..r.exit_id].error.reason = 'reason of '..step[2] end
        w.run(3)
        local needle = 'outward road from auto:9:9 side '..letter(r)..' exit '..r.exit_id..': '..step[1]
        assert(logged(w, needle) == 1, needle)
        if step[2] then assert(logged(w, needle..' ('..step[2]..': reason of '..step[2]..')') == 1) end
        seen[#seen+1] = step[1]
        if step[1] == 'cancelled' then break end
    end
    assert(#seen == 4)
    assert(w.logs[1]:find('^action: %[roads%] outward road from auto:9:9 side %a exit '), w.logs[1])
    assert(w.logs[2]:find('^warning: '))
end)

test('exits skipped as unsupported are logged once per settlement', function()
    local s = ctown('auto:9:9', 300, 0, {{'+x'}, {'-x'}, {'+z'}})
    s.exits[3].profile[1].name = 'default:stone'   -- not a gate profile Roads can use
    local w = new_world(s, {busy = true})
    w.make({log = logging(w)}); w.busy = false
    drain(w)
    assert(logged(w, 'skip 1 unsupported exit(s): '..s.exits[3].id) == 1, table.concat(w.logs, '\n'))
    assert(logged(w, 'unsupported exit') == 1)
end)

test('a direction that ends without an operation starting logs its reason once', function()
    -- A refused start: the exit stays tried, so it is logged once however long polling continues.
    local w = new_world(ctown('auto:9:9', 300, 0, {{'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', 12}}), {busy = true})
    w.make({log = logging(w)}); w.fail_start = 'already_reserved'; w.busy = false
    w.run(1); w.fail_start = nil; w.busy = true
    w.run(auto.RETRY_DELAY * 2)
    assert(logged(w, ': refused (already_reserved: scripted)') == 1, table.concat(w.logs, '\n'))
    assert(logged(w, 'side E exit ') == 1)
    -- A transient failure spends nothing and logs no outcome.
    local w2 = new_world(ctown('auto:9:9', 300, 0, {{'+x'}}), {busy = true})
    w2.make({log = logging(w2)}); w2.fail_start = 'busy'; w2.busy = false
    w2.run(auto.RETRY_DELAY + 3)
    assert(logged(w2, 'outward road from') == 0)
    -- An exit without a usable target spends its attempt and logs it once.
    local w3 = new_world(ctown('auto:9:9', 300, 0, {{'+x', 'wall_gatehouse', 0}, {'+x', 'wall_gatehouse', 12}}), {busy = true})
    local failing = true
    local flaky = setmetatable({select = function(input)
        if failing then failing = false; return nil, {code = 'no_target', reason = 'nowhere to go', exit_id = input.exit_id} end
        return policy.select(input)
    end}, {__index = policy})
    w3.make({policy = flaky, log = logging(w3)}); w3.busy = false
    w3.run(5)
    assert(logged(w3, ': no_target (no_target: nowhere to go)') == 1 and logged(w3, 'side E exit ') == 1, table.concat(w3.logs, '\n'))
end)

test('is_pending follows the queue and ignores a leftover entry while automatic roads are off or paused', function()
    local w = world()
    w.towns = {town('auto:0:0', 0, 0, {'+x'})}
    at(w, 'p', 0, 0)
    w.make(); w.run(15)
    assert(not w.auto:is_pending('auto:0:0'), 'a baseline town is not pending')
    w.towns[2] = town('auto:3:0', 200, 0, {'+x'})
    w.run(15)
    assert(w.auto:is_pending('auto:3:0'))
    assert(w.auto:set_paused(true))
    assert(w.auto:status().pending == 1 and not w.auto:is_pending('auto:3:0'))
end)

---------------------------------------------------------------------------- local paths (#250)

-- Four directions served by four gates and two leftover east and west gates.
local GATES = {'+x', '-x', '+z', 'minor', '+x2', '-x2'}
-- Finish the main phase of a town: every direction with an exit is built.
local function finish_main(w, outcomes)
    for i = 1, 8 do
        w.run(3)
        if not w.active then return end
        if w.active.path then return end
        local o = outcomes and outcomes[i] or 'built'
        if o == 'failed' then w.finish('failed', 'bounded_no_route') else w.finish(o) end
    end
end
-- The four main roads built, the last one just finished (not yet collected).
local function main_done(w)
    for _ = 1, 4 do w.run(3); assert(w.active and not w.active.path); w.finish('built') end
end
local function path_town(id, gates, building)
    local s = town(id, 200, 0, gates)
    if building then s.structures = {{x1 = 280, z1 = 10, x2 = 288, z2 = 18}} end -- gap 40 from the core; east of '+x2'
    return s
end
-- A world with one new town in its main phase (the first poll sees nothing; the town then completes).
local function path_world(gates, building, make)
    local w = world()
    at(w, 'p', 0, 0)
    ;(make or w.make_paths)(); w.run(15)
    w.towns[#w.towns+1] = path_town('auto:3:0', gates, building)
    w.run(25)
    assert(w.auto:status().pending == 1 and w.auto:is_pending('auto:3:0'))
    return w
end
local function path_exit_ids(w)
    local ids = {}
    for _, r in ipairs(w.path_started) do ids[#ids+1] = r.exit_id end
    return ids
end

test('paths start only after the main directions are finished, one at a time, and the town then completes', function()
    local w = path_world(GATES, true)
    for i = 1, 4 do
        w.run(3)
        assert(#w.started == i and #w.path_started == 0, 'main road '..i..' before any path')
        w.finish('built')
    end
    w.run(2)
    -- Every direction is settled: the entry moves to its path phase (still pending, so the command waits).
    local st = w.auto:status()
    assert(st.pending == 1 and st.pending_list[1].paths and st.pending_list[1].paths.tried == 0)
    assert(w.auto:is_pending('auto:3:0'))
    w.run(2)
    assert(#w.path_started == 1 and #w.started == 4)
    local req = w.path_started[1]
    local used = {}
    for _, r in ipairs(w.started) do used[r.exit_id] = true end
    assert(not used[req.exit_id], 'the leftover exit, not one a main road used')
    -- Both destinations are offered (a building and the road), the coin deciding the order.
    assert(#req.candidates == 2 and req.candidates[1].dest ~= req.candidates[2].dest, #req.candidates)
    local building = req.candidates[1].dest == 'building' and req.candidates[1] or req.candidates[2]
    assert(building.rect.x1 == 280 and building.x == 279)
    -- Nothing else starts while it runs; its finish completes the town.
    w.run(10)
    assert(#w.path_started == 1 and #w.started == 4)
    st = w.auto:status()
    assert(st.current and st.current.exit_id == req.exit_id)
    -- The other leftover exit follows once the first path is done; each exit is tried once.
    w.finish('built'); w.run(3)
    assert(#w.path_started == 2 and w.path_started[2].exit_id ~= req.exit_id and w.auto:is_pending('auto:3:0'))
    w.finish('built'); w.run(3)
    st = w.auto:status()
    assert(st.pending == 0 and st.last.settlement_id == 'auto:3:0' and not w.auto:is_pending('auto:3:0'))
    assert(#w.path_started == 2)
    -- The main phase's directions are still reported as served by the main roads only.
    assert(st.last.outcome == 'complete' and st.last.directions.E and st.last.directions.W)
end)

test('paths start when some directions failed: every direction is settled, four successes are not needed', function()
    local w = path_world(GATES, false)
    -- The first direction's road fails with no writes; its fallback gate then builds; the other direction builds.
    finish_main(w, {'failed', 'built', 'built'})
    w.run(40)
    -- Leftovers: the exit that failed (still open, nothing written) is tried as a path as well.
    local ids = path_exit_ids(w)
    assert(#ids >= 1, 'a path started')
    while w.active do w.finish('built'); w.run(3) end
    w.run(10)
    ids = path_exit_ids(w)
    local seen = {}
    for _, id in ipairs(ids) do assert(not seen[id], 'one try per exit'); seen[id] = true end
    assert(w.auto:status().pending == 0, 'the town completes after its leftover exits')
end)

test('paths wait while another road job holds the slot, then continue', function()
    local w = path_world(GATES, false)
    main_done(w)
    w.busy = true
    w.run(20)
    assert(#w.path_started == 0 and w.auto:status().pending == 1)
    w.busy = false; w.run(3)
    assert(#w.path_started == 1)
end)

test('without main roads the path leads to a building only; with neither the exit is skipped and logged', function()
    local w = world(); w.no_roads = true
    at(w, 'p', 0, 0)
    w.make_paths({log = logging(w)}); w.run(15)
    w.towns[#w.towns+1] = path_town('auto:3:0', GATES, true)
    w.run(25)
    finish_main(w)
    w.run(5)
    assert(#w.path_started == 1 and #w.path_started[1].candidates == 1 and w.path_started[1].candidates[1].dest == 'building')
    w.finish('built'); w.run(3)
    assert(w.auto:status().pending == 0)
    -- A town with no road and no building: the exit is skipped with a reason, nothing starts, the town completes.
    local w2 = world(); w2.no_roads = true
    at(w2, 'p', 0, 0)
    w2.make_paths({log = logging(w2)}); w2.run(15)
    w2.towns[#w2.towns+1] = path_town('auto:3:0', GATES, false)
    w2.run(25)
    finish_main(w2); w2.run(10)
    assert(#w2.path_started == 0 and w2.auto:status().pending == 0)
    assert(logged(w2, ': skipped - this town has no built main road') == 2, table.concat(w2.logs, '\n'))
end)

test('the seeded choice puts both kinds first across exits and fallbacks are kept', function()
    local first = {}
    for i = 1, 30 do
        local s = path_town('auto:'..i..':0', {'+x2'}, true)
        local desc = assert(normalizer:exit(s, s.exits[1].id))
        local list = assert(local_path.destinations(s, desc, (function()
            local m = {}; for x = s.center.x - 70, s.center.x + 70 do m[x..':'..(s.center.z + 60)] = 1 end; return m end)(), '4242'))
        assert(#list == 2)
        first[list[1].dest] = true
    end
    assert(first.road and first.building)
end)

test('setting off: a town finishes after its main phase as before, also one saved in the path phase', function()
    local plain = world()
    at(plain, 'p', 0, 0); plain.make(); plain.run(15)
    plain.towns[#plain.towns+1] = path_town('auto:3:0', GATES, true)
    plain.run(25)
    finish_main(plain); plain.run(10)
    assert(#plain.path_started == 0 and plain.auto:status().pending == 0 and plain.auto:status().last.outcome == 'complete')
    -- Saved in the path phase, then restarted with the setting off.
    local w2 = path_world(GATES, true)
    finish_main(w2); w2.run(2)
    assert(w2.auto:status().pending_list[1].paths)
    w2.finish('interrupted', 'interrupted', 'unknown')
    w2.make(); w2.run(10)
    assert(#w2.path_started == 1 and w2.auto:status().pending == 0 and w2.auto:status().last.outcome == 'complete')
end)

test('pause stops the path phase and resuming continues it', function()
    local w = path_world(GATES, false)
    main_done(w)
    assert(w.auto:set_paused(true))
    w.run(30)
    assert(#w.path_started == 0 and w.auto:status().pending == 1 and not w.auto:is_pending('auto:3:0'))
    assert(w.auto:set_paused(false))
    w.run(6)
    assert(#w.path_started == 1)
end)

test('restart in the path phase: no writes is tried again, maybe written is never tried again', function()
    local gates = GATES
    -- Nothing written: the restart gives the exit back and the same exit starts again.
    local w = path_world(gates, false)
    finish_main(w); w.run(5)
    assert(#w.path_started == 1)
    local first = w.path_started[1].exit_id
    w.finish('interrupted', 'interrupted', 'none')
    w.make_paths(); w.run(5)
    local ids = path_exit_ids(w)
    assert(#ids == 2 and ids[2] == first, table.concat(ids, ','))
    w.finish('built'); w.run(5)
    ids = path_exit_ids(w)
    assert(#ids == 3 and ids[3] ~= first, 'then the other leftover exit')
    w.finish('built'); w.run(5)
    assert(w.auto:status().pending == 0)
    -- Maybe written: the exit stays reserved and is not tried again; the other exit goes on.
    local w2 = path_world(gates, false)
    finish_main(w2); w2.run(5)
    local first2 = w2.path_started[1].exit_id
    w2.finish('interrupted', 'interrupted', 'unknown')
    w2.make_paths(); w2.run(5)
    ids = path_exit_ids(w2)
    assert(#ids == 2 and ids[2] ~= first2, table.concat(ids, ','))
    w2.finish('built'); w2.run(10)
    assert(#path_exit_ids(w2) == 2 and w2.auto:status().pending == 0)
    -- A restart that found the operation finished but never collected counts it as done.
    local w3 = path_world(gates, false)
    finish_main(w3); w3.run(5)
    local first3 = w3.path_started[1].exit_id
    w3.finish('built')
    w3.make_paths(); w3.run(5)
    ids = path_exit_ids(w3)
    assert(#ids == 2 and ids[2] ~= first3)
end)

test('a document saved before local paths loads; its pending towns finish the main phase then try paths', function()
    local w = world()
    at(w, 'p', 150, 0)
    w.towns = {path_town('auto:3:0', GATES, true)}
    w.towns[1].completion_seq = 1
    w.store.data[auto.KEY] = serialize({schema = 1, paused = false, seen = {'auto:3:0'}, cells = {}, floor = 0, head = 1,
        pending = {{id = 'auto:3:0', center = {x = 200, z = 0}, tried = {}, dirs = {}, starts = 0, transient = 0, since = 0}}})
    w.make_paths(); w.run(5)
    local st = w.auto:status()
    assert(st.enabled and st.pending == 1 and st.pending_list[1].paths == nil, 'loaded in the main phase')
    finish_main(w); w.run(5)
    assert(#w.path_started == 1 and w.auto:status().pending_list[1].paths.tried == 1)
    -- A malformed path record is refused like any other malformed state.
    local bad = world()
    bad.store.data[auto.KEY] = serialize({schema = 1, paused = false, seen = {}, cells = {},
        pending = {{id = 'a', tried = {}, phase = 'paths', paths = {tried = {}, starts = -1}}}})
    bad.make_paths()
    assert(bad.auto:status().unreadable)
end)

test('a refused path start keeps the exit tried; a transient one gives it back', function()
    local w = path_world(GATES, false)
    main_done(w)
    w.fail_path_start = 'already_reserved'
    w.run(8)
    local st = w.auto:status()
    assert(#w.path_started == 0 and st.pending == 0, 'refused: every leftover exit is tried once and the town completes')
    local w2 = path_world(GATES, false)
    main_done(w2)
    w2.fail_path_start = 'busy'
    w2.run(5)
    assert(w2.auto:status().pending_list[1].paths.tried == 0, 'a transient failure gives the exit back')
    w2.fail_path_start = nil
    w2.run(40)
    assert(#w2.path_started == 1)
end)

test('status and the admin summary show path progress', function()
    local commands = dofile('src/commands.lua')
    local w = path_world(GATES, false)
    finish_main(w); w.run(5)
    local text = commands.auto_summary(w.auto:status())
    assert(text:find('main roads done, 1 local path exit(s) tried', 1, true), text)
    assert(w.auto:status().current.exit_id == w.path_started[1].exit_id)
end)

test('each path result is recorded as a path, not a gate', function()
    local w = path_world(GATES, false)
    finish_main(w); w.run(5)
    local exit_id = w.active.exit_id
    w.finish('failed', 'bounded_no_route'); w.run(1)
    local last = w.auto:status().last
    assert(last.outcome == 'path' and last.exit_id == exit_id and last.state == 'failed' and last.code == 'bounded_no_route')
end)

print('ok - '..count..' automatic outward start tests')
