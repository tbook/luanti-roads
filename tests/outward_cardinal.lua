-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure tests for the cardinal assignment of automatic initial outward roads
-- (#74). Real Towns records are normalized by the real towns_adapter exit
-- normalizer; the rest is synthetic input with explicit states and operations.
local cardinal = dofile('src/outward_cardinal.lua')
local adapter = dofile('src/towns_adapter.lua')
local real = dofile('tests/towns_real_settlements.lua')
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('outward cardinal '..name..': '..tostring(err)) end
    count = count + 1
end

local normalizer = adapter.new(function() return nil end) -- exit() never calls Towns
local function record(id)
    for _, s in ipairs(real) do if s.id == id then return s end end
    error('missing real record '..id)
end
-- Real exits as the planner receives them: normalized, or unsupported with the reason.
local function real_exits(id)
    local s, out = record(id), {}
    for _, e in ipairs(s.exits) do
        local desc, why = normalizer:exit(s, e.id)
        if desc then
            out[#out+1] = {id=desc.exit_id, source=desc.source, direction=desc.direction, anchor=desc.anchor}
        else
            out[#out+1] = {id=e.id, source=e.source, unsupported=why.reason}
        end
    end
    return out, s.center
end

local function gate(id, source, d, anchor)
    return {id=id, source=source, direction={x=d[1], z=d[2]}, anchor={x=anchor[1], z=anchor[2]}}
end
-- A town centred on the origin with one wall gatehouse facing each direction.
local function four_gates()
    return {
        gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10}),
        gate('g_e', 'wall_gatehouse', {1, 0}, {10, 0}),
        gate('g_s', 'wall_gatehouse', {0, -1}, {0, -10}),
        gate('g_w', 'wall_gatehouse', {-1, 0}, {-10, 0}),
    }
end
local ORIGIN = {x=0, z=0}

local function plan(input)
    local result, why = cardinal.plan(input)
    assert(result, why and (why.code..': '..tostring(why.reason)) or 'no result')
    return result
end
local function input(exits, extra)
    local t = {center=ORIGIN, exits=exits}
    for k, v in pairs(extra or {}) do t[k] = v end
    return t
end
local function status(result, L) return result.directions[L].status, result.directions[L].code end

-- Deterministic text of the whole result, used to compare runs.
local function dump(result)
    local parts = {}
    for _, L in ipairs(cardinal.ORDER) do
        local d = result.directions[L]
        parts[#parts+1] = table.concat({L, d.status, tostring(d.exit_id), tostring(d.relation), tostring(d.code)}, ':')
    end
    for _, o in ipairs(result.order) do parts[#parts+1] = '>'..o.direction..'='..o.exit_id..'/'..o.relation end
    parts[#parts+1] = 'next='..tostring(result.next_direction)
    return table.concat(parts, ' ')
end

test('real auto:1:-1 gives aligned N, E and W, and a turn for S from a postern facing east', function()
    local exits, center = real_exits('auto:1:-1')
    local result = plan({center=center, exits=exits})
    local N, E, S, W = result.directions.N, result.directions.E, result.directions.S, result.directions.W
    assert(N.status == 'assigned' and N.exit_id == '+z:1534:-282' and N.relation == 'aligned')
    assert(E.status == 'assigned' and E.exit_id == '+x:1614:-304' and E.relation == 'aligned')
    assert(S.status == 'assigned' and S.exit_id == '+x:1616:-366' and S.relation == 'turn')
    assert(W.status == 'assigned' and W.exit_id == '-x:1451:-336' and W.relation == 'aligned')
    -- Aligned assignments run first in N,E,S,W order, then the turn.
    assert(dump(result) == 'N:assigned:+z:1534:-282:aligned:nil E:assigned:+x:1614:-304:aligned:nil '
        ..'S:assigned:+x:1616:-366:turn:nil W:assigned:-x:1451:-336:aligned:nil '
        ..'>N=+z:1534:-282/aligned >E=+x:1614:-304/aligned >W=-x:1451:-336/aligned >S=+x:1616:-366/turn next=N')
end)

test('real auto:1:-2 has three aligned exits and reports N as exits_used', function()
    local exits, center = real_exits('auto:1:-2')
    local result = plan({center=center, exits=exits})
    assert(status(result, 'E') == 'assigned' and result.directions.E.exit_id == '+x:1442:-1754')
    assert(status(result, 'W') == 'assigned' and result.directions.W.exit_id == '-x:1281:-1692')
    assert(status(result, 'S') == 'assigned' and result.directions.S.exit_id == '-z:1360:-1775')
    local N = result.directions.N
    assert(N.status == 'unavailable' and N.code == 'exits_used')
    local taken = {}
    for _, id in ipairs(N.exit_ids) do taken[id] = true end
    assert(#N.exit_ids == 2 and taken['+x:1442:-1754'] and taken['-x:1281:-1692'])
    assert(#result.order == 3 and result.next_direction == 'E')
end)

test('real auto:1:-1 exits all normalize, so none is reported unsupported', function()
    local exits, center = real_exits('auto:1:-1')
    for _, e in ipairs(exits) do assert(e.direction and e.anchor, 'real exit did not normalize: '..e.id) end
    local result = plan({center=center, exits=exits})
    assert(#result.unsupported == 0)
end)

test('four suitably facing gates are all aligned in N,E,S,W order', function()
    local result = plan(input(four_gates()))
    for _, L in ipairs({'N', 'E', 'S', 'W'}) do
        assert(status(result, L) == 'assigned' and result.directions[L].relation == 'aligned')
    end
    assert(dump(result) == 'N:assigned:g_n:aligned:nil E:assigned:g_e:aligned:nil '
        ..'S:assigned:g_s:aligned:nil W:assigned:g_w:aligned:nil '
        ..'>N=g_n/aligned >E=g_e/aligned >S=g_s/aligned >W=g_w/aligned next=N')
end)

test('a minor aligned exit is preferred over a major exit that would need a turn', function()
    local result = plan(input({
        gate('gate_n', 'wall_gatehouse', {0, 1}, {0, 10}),
        gate('post_e', 'wall_postern', {1, 0}, {10, 0}),
    }))
    assert(result.directions.N.exit_id == 'gate_n' and result.directions.N.relation == 'aligned')
    assert(result.directions.E.exit_id == 'post_e' and result.directions.E.relation == 'aligned')
    -- S could turn from post_e and W from gate_n, but both are already used aligned.
    assert(status(result, 'S') == 'unavailable' and result.directions.S.code == 'exits_used')
    assert(status(result, 'W') == 'unavailable' and result.directions.W.code == 'exits_used')
end)

test('most directions served outranks major-first when two N-facing exits exist', function()
    -- Either N-facing exit can serve N aligned, and the other can turn E. Serving two
    -- directions with one turn beats serving only N, so the minor postern takes N and
    -- the major gate turns east (the gate sits further east, so its turn deficit is smaller).
    local result = plan(input({
        gate('post_n', 'wall_postern', {0, 1}, {0, 10}),
        gate('gate_n', 'wall_gatehouse', {0, 1}, {3, 10}),
    }))
    assert(result.directions.N.exit_id == 'post_n' and result.directions.N.relation == 'aligned')
    assert(result.directions.E.exit_id == 'gate_n' and result.directions.E.relation == 'turn')
    assert(#result.order == 2 and result.next_direction == 'N')
end)

test('major aligned gate is preferred when only one direction can use the exits', function()
    -- The two N-facing gates are both aligned; with the same centre offset the major one wins.
    local result = plan(input({
        gate('post_n', 'wall_postern', {0, 1}, {0, 10}),
        gate('gate_n', 'wall_gatehouse', {0, 1}, {0, 12}),
    }))
    assert(result.directions.N.exit_id == 'gate_n' and result.directions.N.relation == 'aligned')
end)

test('an exit with only the opposite facing gives no_exit_for_direction with the opposite listed', function()
    local result = plan(input({gate('g_e', 'wall_gatehouse', {1, 0}, {10, 0})}))
    local W = result.directions.W
    assert(W.status == 'unavailable' and W.code == 'no_exit_for_direction')
    assert(#W.opposite == 1 and W.opposite[1] == 'g_e')
    assert(result.directions.E.status == 'assigned')
end)

test('unsupported exits are listed and never assigned', function()
    local result = plan(input({
        {id='bad_n', source='wall_gatehouse', unsupported='exit width 3 is unsupported'},
        gate('g_s', 'wall_gatehouse', {0, -1}, {0, -10}),
    }))
    local N = result.directions.N
    assert(N.code == 'no_exit_for_direction' and N.unsupported[1] == 'bad_n')
    assert(result.unsupported[1].id == 'bad_n' and result.unsupported[1].reason:find('width'))
    assert(result.directions.S.exit_id == 'g_s')
end)

test('tried and claimed exits are excluded, and blocked is reported for claimed ones', function()
    local one = {gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10})}
    local tried = plan(input(one, {states={g_n='tried'}}))
    assert(tried.directions.N.code == 'no_exit_for_direction')

    local claimed = plan(input(one, {states={g_n='claimed'}}))
    assert(claimed.directions.N.code == 'blocked' and claimed.directions.N.exit_ids[1] == 'g_n')

    for _, s in ipairs({'active', 'unreadable'}) do
        local r = plan(input(one, {states={g_n=s}}))
        assert(r.directions.N.code == 'blocked')
    end
    local open = plan(input(one, {states={g_n='open'}}))
    assert(open.directions.N.exit_id == 'g_n')

    -- With all four gates, a tried N gate leaves E, S and W unaffected.
    local four = plan(input(four_gates(), {states={g_n='tried'}}))
    assert(four.directions.E.status == 'assigned' and four.directions.W.status == 'assigned')
end)

test('a built operation serves its direction and its exit is not reused', function()
    local result = plan(input(four_gates(), {
        operations={{exit_id='g_e', status='built', assigned='E'}}}))
    local E = result.directions.E
    assert(E.status == 'served' and E.code == 'served' and E.exit_id == 'g_e' and E.relation == 'aligned')
    assert(result.directions.N.status == 'assigned')
    for _, o in ipairs(result.order) do assert(o.direction ~= 'E' and o.exit_id ~= 'g_e') end
    assert(#result.order == 3 and result.next_direction == 'N')
end)

test('legacy operations without an assigned direction infer it from the source direction', function()
    local result = plan(input(four_gates(), {
        operations={{exit_id='g_w', status='partial', source_direction={x=-1, z=0}}}}))
    assert(result.directions.W.status == 'served' and result.directions.W.exit_id == 'g_w')
    assert(result.directions.W.relation == 'aligned')
    assert(status(result, 'N') == 'assigned' and status(result, 'E') == 'assigned')
end)

test('an interrupted operation with unknown writes is uncertain and final', function()
    local result = plan(input(four_gates(), {
        operations={{exit_id='g_s', status='interrupted', writes_known=false, assigned='S'}},
        attempts={S=0}}))
    local S = result.directions.S
    assert(S.status == 'uncertain' and S.code == 'uncertain' and S.exit_id == 'g_s')
    for _, o in ipairs(result.order) do assert(o.direction ~= 'S') end

    -- Known writes are not a reservation: the direction is planned again.
    local known = plan(input(four_gates(), {
        operations={{exit_id='g_s', status='interrupted', writes_known=true, assigned='S'}}}))
    assert(known.directions.S.status == 'assigned' and known.directions.S.exit_id == 'g_s')
end)

test('four attempts exhaust a direction and it takes no exit', function()
    local result = plan(input(four_gates(), {attempts={N=4, E=1}}))
    local N = result.directions.N
    assert(N.status == 'unavailable' and N.code == 'attempts_exhausted')
    assert(result.directions.E.status == 'assigned')
    for _, o in ipairs(result.order) do assert(o.direction ~= 'N') end
    assert(result.next_direction == 'E')
end)

test('a direction with three attempts used may still take a fourth exit', function()
    local result = plan(input(four_gates(), {attempts={N=3}}))
    assert(result.directions.N.status == 'assigned' and result.directions.N.exit_id == 'g_n')
end)

test('a served direction does not count against attempts', function()
    local result = plan(input(four_gates(), {
        operations={{exit_id='g_n', status='built', assigned='N'}}, attempts={N=4}}))
    assert(result.directions.N.status == 'served')
end)

test('insufficient exits report the reason for every direction', function()
    local result = plan(input({gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10})}))
    assert(result.directions.N.status == 'assigned')
    assert(result.directions.E.code == 'exits_used' and result.directions.W.code == 'exits_used')
    assert(result.directions.S.code == 'no_exit_for_direction' and result.directions.S.status == 'unavailable')
    assert(result.next_direction == 'N' and #result.order == 1)
end)

test('deterministic under input shuffling and repeated runs', function()
    local exits, center = real_exits('auto:1:-1')
    local expected = dump(plan({center=center, exits=exits}))
    local reversed = {}
    for i = #exits, 1, -1 do reversed[#reversed+1] = exits[i] end
    assert(dump(plan({center=center, exits=reversed})) == expected)
    for shift = 1, #exits - 1 do
        local rotated = {}
        for i = 1, #exits do rotated[i] = exits[(i + shift - 1) % #exits + 1] end
        assert(dump(plan({center=center, exits=rotated})) == expected)
    end
    local gates = four_gates()
    local base = dump(plan(input(gates)))
    assert(dump(plan(input({gates[4], gates[2], gates[1], gates[3]}))) == base)
    assert(dump(plan(input(gates))) == base)
end)

test('aligned assignments come before turns, and the turn takes the exit furthest toward S', function()
    -- Both posterns face E, so E takes the nearer one aligned and S turns from the farther one.
    local result = plan(input({
        gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10}),
        gate('e_far', 'wall_postern', {1, 0}, {10, -20}),
        gate('e_near', 'wall_postern', {1, 0}, {10, -2}),
    }))
    assert(result.directions.E.exit_id == 'e_near' and result.directions.E.relation == 'aligned')
    assert(result.directions.S.exit_id == 'e_far' and result.directions.S.relation == 'turn')
    local o = result.order
    assert(#o == 3 and o[1].direction == 'N' and o[2].direction == 'E' and o[3].direction == 'S')
    assert(o[1].relation == 'aligned' and o[2].relation == 'aligned' and o[3].relation == 'turn')
    assert(result.next_direction == 'N')
end)

test('a gate used as a turn for one direction cannot serve another', function()
    -- One N-facing gate can serve N as aligned, or turn toward E or W; only one may take it.
    local result = plan(input({gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10})}))
    local served = 0
    for _, L in ipairs(cardinal.ORDER) do
        if result.directions[L].status == 'assigned' then served = served + 1 end
    end
    assert(served == 1 and result.directions.N.exit_id == 'g_n')
    assert(result.directions.E.code == 'exits_used' and result.directions.W.code == 'exits_used')
    assert(result.directions.S.code == 'no_exit_for_direction')
end)

test('invalid input fails closed', function()
    local ok, why = cardinal.plan(nil)
    assert(not ok and why.code == 'invalid_input')
    ok, why = cardinal.plan({center={x=0}, exits={}})
    assert(not ok and why.code == 'invalid_input')
    ok, why = cardinal.plan(input({gate('a', 'wall_gatehouse', {1, 1}, {0, 0})}))
    assert(not ok and why.code == 'invalid_input')
    ok, why = cardinal.plan(input({gate('a', 'wall_gatehouse', {0, 1}, {0, 0}), gate('a', 'wall_gatehouse', {0, 1}, {0, 0})}))
    assert(not ok and why.code == 'invalid_input')
    ok, why = cardinal.plan(input(four_gates(), {states={g_n='bogus'}}))
    assert(not ok and why.code == 'invalid_input')
    ok, why = cardinal.plan(input(four_gates(), {operations={{status='built', assigned='N'}}}))
    assert(not ok and why.code == 'invalid_input')
    ok, why = cardinal.plan(input(four_gates(), {attempts={N=-1}}))
    assert(not ok and why.code == 'invalid_input')
end)

test('terminal, unrecognized and known-write interrupted operations are ignored', function()
    for _, s in ipairs({'failed', 'cancelled', 'succeeded', 'mystery'}) do
        local r = plan(input(four_gates(), {operations={{exit_id='g_n', status=s, assigned='N'}}}))
        assert(r.directions.N.status == 'assigned' and r.directions.N.exit_id == 'g_n', s)
    end
    local known = plan(input(four_gates(), {operations={
        {exit_id='g_n', status='interrupted', writes_known=true, assigned='N'}}}))
    assert(known.directions.N.status == 'assigned')
end)

test('several operations on one exit resolve by status, not input order', function()
    local uncertain = {exit_id='g_n', status='interrupted', writes_known=false, assigned='N', id=1}
    local served = {exit_id='g_n', status='built', assigned='N', id=2}
    for _, ops in ipairs({{uncertain, served}, {served, uncertain}}) do
        local r = plan(input(four_gates(), {operations=ops}))
        assert(r.directions.N.status == 'served' and r.directions.N.exit_id == 'g_n')
    end
end)

test('several same-rank operations on one exit resolve by smaller id regardless of order', function()
    local x = {exit_id='g_n', status='built', assigned='N', id='op-b'}
    local y = {exit_id='g_n', status='built', assigned='E', id='op-a'}
    local one = {gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10})}
    local first = plan(input(one, {operations={x, y}}))
    local second = plan(input(one, {operations={y, x}}))
    assert(dump(first) == dump(second))
    -- op-a (assigned E) wins: E is served by g_n as a turn, and N is blocked by its own gate.
    assert(first.directions.E.status == 'served' and first.directions.E.exit_id == 'g_n')
    assert(first.directions.E.relation == 'turn')
    assert(first.directions.N.status == 'unavailable' and first.directions.N.code == 'no_exit_for_direction')
end)

test('a reserving operation without a cardinal direction reserves its exit and serves nothing', function()
    local r = plan(input({gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10})},
        {operations={{exit_id='g_n', status='building', assigned='diagonal'}}}))
    local N = r.directions.N
    assert(N.status == 'unavailable' and N.code == 'no_exit_for_direction')
    assert(#N.in_use == 1 and N.in_use[1] == 'g_n')
    assert(N.reason:find('in use by existing road', 1, true) and N.reason:find('g_n', 1, true))
    assert(#r.order == 0 and r.next_direction == nil)
end)

test('an unserved direction whose only exits are held by existing roads names them', function()
    -- g_e is served as a turn for S by an existing road, so N (where g_e would turn) and E
    -- (where it is aligned) have no usable exit, and their reasons name g_e.
    local r = plan(input({gate('g_e', 'wall_gatehouse', {1, 0}, {10, 0})},
        {operations={{exit_id='g_e', status='built', assigned='S'}}}))
    assert(r.directions.S.status == 'served' and r.directions.S.relation == 'turn')
    local N, E = r.directions.N, r.directions.E
    assert(N.code == 'no_exit_for_direction' and N.in_use[1] == 'g_e')
    assert(N.reason:find('in use by existing road', 1, true) and N.reason:find('g_e', 1, true))
    assert(E.code == 'no_exit_for_direction' and E.in_use[1] == 'g_e')
    assert(E.reason:find('in use by existing road', 1, true))
    assert(r.directions.W.code == 'no_exit_for_direction' and #r.directions.W.in_use == 0)
end)

test('two exits claiming one direction: served beats uncertain, then the smaller exit id', function()
    local gates = {
        gate('g_n', 'wall_gatehouse', {0, 1}, {0, 10}),
        gate('post_n', 'wall_postern', {0, 1}, {3, 10}),
    }
    local ops = {
        {exit_id='g_n', status='interrupted', writes_known=false, assigned='N'},
        {exit_id='post_n', status='built', assigned='N'},
    }
    local r1 = plan(input(gates, {operations=ops}))
    assert(r1.directions.N.status == 'served' and r1.directions.N.exit_id == 'post_n')
    local r2 = plan(input(gates, {operations={ops[2], ops[1]}}))
    assert(dump(r1) == dump(r2))

    local tie = plan(input(gates, {operations={
        {exit_id='post_n', status='interrupted', writes_known=false, assigned='N'},
        {exit_id='g_n', status='interrupted', writes_known=false, assigned='N'},
    }}))
    assert(tie.directions.N.status == 'uncertain' and tie.directions.N.exit_id == 'g_n')
end)

print('ok - '..count..' outward cardinal assignment tests')
