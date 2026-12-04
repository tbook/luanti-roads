-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure tests for automatic outward starts (#42). Towns, players, the clock,
-- storage and the outward service are scripted; the real selection policy and
-- the real Towns exit normalizer run.
local auto = dofile('src/outward_auto.lua')
local policy = dofile('src/outward_policy.lua')
local adapter = dofile('src/towns_adapter.lua')
local fixture = dofile('tests/towns_fixture.lua')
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
        if sid == nil then return w.active and copy(w.active) or nil end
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
        if op and (op.state == 'built' or op.state == 'partial') then return 'reserved', {state = op.state} end
        return 'open'
    end
    function service:start(request)
        if w.fail_start then return nil, {code = w.fail_start, reason = 'scripted'} end
        if w.busy or w.active then return nil, {code = 'busy', reason = 'slot'} end
        w.started[#w.started+1] = request
        local op = {op_id = request.settlement_id..'/op'..#w.started, settlement_id = request.settlement_id,
            exit_id = request.exit_id, state = 'planning', active = true}
        w.active = op; w.state[request.settlement_id] = op
        return {op_id = op.op_id, state = 'planning'}
    end
    w.service = service
    -- Finish the active operation with a terminal state.
    function w.finish(state, code)
        local op = w.active
        w.active = nil
        op.state = state; op.active = false
        if code then op.error = {code = code} end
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
            towns = w.towns_api, policy = policy, service = service,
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

test('a town completing in observed land is new and builds every major gate sequentially', function()
    local w = world()
    w.towns = {town('auto:0:0', 0, 0)}
    at(w, 'p', 0, 0)
    w.make(); w.run(25)
    w.towns[#w.towns+1] = town('auto:3:0', 200, 0, {'+x', '-x', '+z', 'minor'})
    w.run(25)
    local st = w.auto:status()
    assert(st.accepted == 1 and st.pending == 1 or #w.started == 1, 'accepted')
    w.run(3)
    assert(#w.started == 1 and w.started[1].settlement_id == 'auto:3:0' and w.started[1].requester == 'roads:auto')
    assert(#w.started[1].candidates >= 1)
    local first = w.started[1].exit_id
    -- Nothing else starts while the first operation holds the slot.
    w.run(20)
    assert(#w.started == 1)
    w.finish('built')
    w.run(3)
    assert(#w.started == 2 and w.started[2].exit_id ~= first)
    w.finish('built'); w.run(3)
    assert(#w.started == 3)
    w.finish('built'); w.run(5)
    -- Three major gates built; the minor postern is never started and the entry is done.
    assert(#w.started == 3, #w.started)
    local seen_exit = {}
    for _, r in ipairs(w.started) do
        assert(not seen_exit[r.exit_id] and not r.exit_id:find('^%-z'), r.exit_id)
        seen_exit[r.exit_id] = true
    end
    st = w.auto:status()
    assert(st.pending == 0 and st.last.outcome == 'complete', tostring(st.last and st.last.outcome))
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
    assert(commands.register(engine, {status = function() return {state = 'idle'} end}, surface, function() return {} end, nil,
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

print('ok - '..count..' automatic outward start tests')
