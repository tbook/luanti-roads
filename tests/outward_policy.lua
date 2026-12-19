-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure tests for the /roads_outward selection policy. The real Towns adapter
-- normalizes exits; eligibility comes from a plain table standing in for the
-- service.
local policy = dofile('src/outward_policy.lua')
local adapter = dofile('src/towns_adapter.lua')
local towns = dofile('tests/towns_fixture.lua')
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('outward policy '..name..': '..tostring(err)) end
    count = count + 1
end

local DIRS = {{x=1, z=0}, {x=-1, z=0}, {x=0, z=1}, {x=0, z=-1}}
local normalizer = adapter.new(function() return nil end) -- exit() never calls Towns

-- A fixture exit whose first column sits at (x, z).
local function placed_exit(d, kind, width, x, z)
    local e = towns.exit(d, kind, width)
    local dx, dz = x - e.columns[1].x, z - e.columns[1].z
    for _, c in ipairs(e.columns) do c.x = c.x + dx; c.z = c.z + dz end
    e.id = e.id:match('^(..)')..':'..e.columns[1].x..':'..e.columns[1].z
    return e
end

local function town(id, cx, cz, exits, half)
    local s = towns.settlement(id, exits)
    s.center = {x=cx, y=1, z=cz}
    half = half or 40
    s.reservation = {min={x=cx-half, y=-10, z=cz-half}, max={x=cx+half, y=40, z=cz+half}}
    -- The built footprint fills the reservation here, so nothing may land inside it.
    s.core = {x1=cx-half, z1=cz-half, x2=cx+half, z2=cz+half}; s.structures = {}
    return s
end

-- Eligibility map: a settlement key, or 'settlement/exit'. Anything else is open.
local function states(map)
    return function(sid, eid)
        if map[sid] then return map[sid] end
        if eid and map[sid..'/'..eid] then return map[sid..'/'..eid] end
        return 'open'
    end
end

local function request(settlements, overrides)
    local r = {requester={x=0, z=0}, world_seed='4242', settlements=settlements,
        exit=function(s, id) return normalizer:exit(s, id) end, eligibility=states({})}
    for k, v in pairs(overrides or {}) do r[k] = v end
    return r
end

-- Independent statement of the nominal planning landing.
local function nominal_of(desc)
    local dx, dz = desc.direction.x, desc.direction.z
    local centre = math.floor((desc.offsets.min + desc.offsets.max) / 2 + 0.5)
    return {x = desc.anchor.x + (desc.length + 1) * dx + centre * (-dz),
        z = desc.anchor.z + (desc.length + 1) * dz + centre * dx}
end

local function same_targets(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do if a[i].x ~= b[i].x or a[i].z ~= b[i].z then return false end end
    return true
end

test('nearest open settlement wins, ties break by identity, blocked records are skipped', function()
    local near = town('auto:2:0', 100, 0, {placed_exit({x=1, z=0}, 'flat', 2, 150, 0)})
    local tie = town('auto:0:5', 0, 100, {placed_exit({x=0, z=1}, 'flat', 2, 0, 150)})
    local far = town('auto:1:0', 300, 0, {placed_exit({x=1, z=0}, 'flat', 2, 350, 0)})
    local chosen = assert(policy.select(request({far, tie, near})))
    assert(chosen.settlement_id == 'auto:0:5', chosen.settlement_id) -- equal distance, lower id
    assert(chosen.exit_id == '+z:0:150' and math.abs(chosen.settlement_distance - 100) < 1e-9)
    assert(policy.select(request({near, far, tie})).settlement_id == 'auto:0:5') -- input order is irrelevant
    chosen = assert(policy.select(request({far, tie, near}, {eligibility = states({['auto:0:5'] = 'reserved'})})))
    assert(chosen.settlement_id == 'auto:2:0')
    chosen = assert(policy.select(request({far, tie, near}, {eligibility = states({['auto:0:5'] = 'reserved', ['auto:2:0'] = 'unreadable'})})))
    assert(chosen.settlement_id == 'auto:1:0')
end)

test('radius is horizontal and inclusive at 512 nodes', function()
    local edge = town('auto:9:0', 512, 0, {placed_exit({x=1, z=0}, 'flat', 2, 562, 0)})
    local beyond = town('auto:8:0', 513, 0, {placed_exit({x=1, z=0}, 'flat', 2, 563, 0)})
    local diagonal = town('auto:7:7', 363, 363, {placed_exit({x=1, z=0}, 'flat', 2, 413, 363)}) -- about 513.4 nodes
    local chosen = assert(policy.select(request({beyond, diagonal, edge})))
    assert(chosen.settlement_id == 'auto:9:0')
    local none, err = policy.select(request({beyond, diagonal}))
    assert(not none and err.code == 'no_eligible_settlement' and err.considered == 0 and err.radius == 512)
    assert(err.reason == 'no completed settlement within 512 nodes', err.reason) -- none nearby: plain text
    assert(#err.blocked == 0)
    -- The requester position is what counts, not the settlement's y value.
    edge.center.y = -900
    assert(policy.select(request({edge})).settlement_id == 'auto:9:0')
end)

test('reserved, unreadable and busy settlements are excluded and reported', function()
    local a = town('auto:1:0', 100, 0, {placed_exit({x=1, z=0}, 'flat', 2, 150, 0)})
    local b = town('auto:0:1', 0, 100, {placed_exit({x=0, z=1}, 'flat', 2, 0, 150)})
    local c = town('auto:3:0', 200, 0, {placed_exit({x=1, z=0}, 'flat', 2, 250, 0)})
    local none, err = policy.select(request({a, b, c}, {eligibility = states({
        ['auto:1:0'] = 'reserved', ['auto:0:1'] = 'unreadable', ['auto:3:0'] = 'active'})}))
    assert(not none and err.code == 'no_eligible_settlement' and err.considered == 3)
    assert(#err.blocked == 3 and err.blocked[1].settlement_id == 'auto:0:1' and err.blocked[1].state == 'unreadable')
    assert(err.blocked[2].state == 'reserved' and err.blocked[3].state == 'active')
    -- Each skipped settlement carries its own reason; the summary counts what was found.
    assert(err.blocked[1].reason == 'has an unreadable outward record and is not usable', err.blocked[1].reason)
    assert(err.blocked[2].reason == 'is reserved for outward roads', err.blocked[2].reason)
    assert(err.blocked[3].reason == 'already has an outward road in progress', err.blocked[3].reason)
    assert(err.reason:find('3 found, none open', 1, true), err.reason)
    -- An unrecognised state is reported as not usable rather than hidden.
    none, err = policy.select(request({a}, {eligibility = states({['auto:1:0'] = 'mystery'})}))
    assert(not none and err.blocked[1].state == 'mystery' and err.blocked[1].reason == 'is not usable')
end)

test('exits are chosen in stable order; reserved and unsupported exits are skipped', function()
    local a = normalizer
    local s = town('auto:5:5', 200, 0, {
        placed_exit({x=1, z=0}, 'flat', 2, 240, 0),     -- +x:240:0, reserved below
        placed_exit({x=0, z=1}, 'flat', 2, 200, 150),   -- +z:200:150, unsupported below
        placed_exit({x=-1, z=0}, 'flat', 2, 160, 0)})   -- -x:160:0, open
    local unsupported = '+z:200:150'
    local function exit_fn(settlement, id)
        if id == unsupported then return nil, {code = 'unsupported_exit', reason = 'test'} end
        return a:exit(settlement, id)
    end
    local chosen = assert(policy.select(request({s}, {exit = exit_fn,
        eligibility = states({['auto:5:5/+x:240:0'] = 'partial'})})))
    assert(chosen.exit_id == '-x:160:0', chosen.exit_id)

    -- Every eligible settlement without a usable exit is reported.
    local other = town('auto:6:6', 300, 0, {placed_exit({x=1, z=0}, 'flat', 2, 340, 0)})
    local none, err = policy.select(request({s, other}, {exit = exit_fn, eligibility = states({
        ['auto:5:5/+x:240:0'] = 'partial', ['auto:5:5/-x:160:0'] = 'reserved',
        ['auto:6:6/+x:340:0'] = 'partial'})}))
    assert(not none and err.code == 'no_usable_exit' and err.settlement_id == 'auto:5:5', err and err.code)
    assert(#err.skipped == 4)
    local seen = {}
    for _, item in ipairs(err.skipped) do seen[item.settlement_id..'/'..item.exit_id] = item.state end
    assert(seen['auto:5:5/+x:240:0'] == 'partial' and seen['auto:5:5/-x:160:0'] == 'reserved'
        and seen['auto:5:5/'..unsupported] == 'unsupported' and seen['auto:6:6/+x:340:0'] == 'partial')
end)

test('nearest open settlement with no usable exit falls back to the next eligible settlement', function()
    local near = town('auto:1:0', 100, 0, {placed_exit({x=1, z=0}, 'flat', 2, 140, 0)})
    local far = town('auto:2:0', 200, 0, {placed_exit({x=0, z=1}, 'flat', 2, 200, 40)})
    local result = assert(policy.select(request({far, near}, {eligibility = states({
        ['auto:1:0/+x:140:0'] = 'partial'})})))
    assert(result.settlement_id == 'auto:2:0' and result.exit_id == '+z:200:40')
end)

test('open settlement with no published exits has an explicit no-usable-exit diagnostic', function()
    local s = town('auto:0:0', 100, 0, {})
    local result, err = policy.select(request({s}))
    assert(not result and err.code == 'no_usable_exit')
    assert(#err.no_exits == 1 and err.no_exits[1].settlement_id == 'auto:0:0')
    assert(err.no_exits[1].reason == 'has no published exits')
end)

test('selection caps work at the nearest 32 settlements and reports bounded no-exit details', function()
    local settlements, calls = {}, 0
    for i = 1, 33 do
        local id = string.format('auto:%02d:0', i)
        settlements[#settlements + 1] = town(id, i * 10, 0,
            {placed_exit({x=1, z=0}, 'flat', 2, i * 10 + 40, 0)})
    end
    local result, err = policy.select(request(settlements, {
        eligibility = function() calls = calls + 1; return 'open' end,
        exit = function() return nil, {reason = 'unsupported fixture'} end,
    }))
    assert(not result and err.code == 'no_usable_exit')
    assert(calls == policy.MAX_SETTLEMENTS, calls)
    assert(err.considered == 32 and #err.skipped == 32)
    assert(err.skipped[1].settlement_id == 'auto:01:0' and err.skipped[32].settlement_id == 'auto:32:0')
end)

test('candidates keep distance, angle, reservation and separation bounds for every exit shape', function()
    local checked = 0
    for _, d in ipairs(DIRS) do
        for _, kind in ipairs({'flat', 'down', 'up'}) do
            for _, width in ipairs({2, 4}) do
                for _, seed in ipairs({'1', '77'}) do
                    -- Exit at negative coordinates; the reservation box reaches 80 nodes out
                    -- so some seeded draws must be rejected and replaced.
                    local ex, ez = -120, -40
                    local e = placed_exit(d, kind, width, ex, ez)
                    local s = town('auto:-4:-1', ex, ez, {e}, 80)
                    local r = assert(policy.select(request({s}, {world_seed = seed})))
                    local desc = r.descriptor
                    local nominal = nominal_of(desc)
                    assert(r.nominal.x == nominal.x and r.nominal.z == nominal.z)
                    assert(#r.candidates >= 1 and #r.candidates <= 4)
                    local res = desc.reservation
                    for i, t in ipairs(r.candidates) do
                        assert(t.x == math.floor(t.x) and t.z == math.floor(t.z), 'integer')
                        local vx, vz = t.x - nominal.x, t.z - nominal.z
                        local dist = math.sqrt(vx * vx + vz * vz)
                        assert(dist >= 64 - 1e-9 and dist <= 128 + 1e-9, 'distance ' .. dist)
                        local cos = (vx * d.x + vz * d.z) / dist
                        assert(cos >= math.cos(math.pi / 4) - 1e-9, 'angle')
                        assert(not (t.x >= res.x1 and t.x <= res.x2 and t.z >= res.z1 and t.z <= res.z2), 'reservation')
                        local rx, rz = t.x - desc.anchor.x, t.z - desc.anchor.z
                        assert(rx * rx + rz * rz <= 192 * 192, 'requested separation')
                        assert(dist + 14 <= 192, 'resolved bound')
                        for j = 1, i - 1 do
                            assert(not (r.candidates[j].x == t.x and r.candidates[j].z == t.z), 'duplicate')
                        end
                        checked = checked + 1
                    end
                end
            end
        end
    end
    assert(checked >= 40, checked)
end)

test('unrestricted exits produce four distinct candidates; seeds and exits change them', function()
    local s = town('auto:2:2', 300, 0, {placed_exit({x=1, z=0}, 'flat', 2, 340, 0), placed_exit({x=0, z=1}, 'flat', 2, 300, 40)}, 10)
    local first = assert(policy.select(request({s})))
    assert(#first.candidates == 4 and first.exit_id == '+x:340:0')
    local again = assert(policy.select(request({s})))
    assert(same_targets(first.candidates, again.candidates), 'reproducible')
    local other_seed = assert(policy.select(request({s}, {world_seed = '4243'})))
    assert(not same_targets(first.candidates, other_seed.candidates), 'seed')
    local other_exit = assert(policy.select(request({s}, {eligibility = states({['auto:2:2/+x:340:0'] = 'partial'})})))
    assert(other_exit.exit_id == '+z:300:40' and not same_targets(first.candidates, other_exit.candidates), 'exit')
    -- A smaller count is a prefix of the same ordered sequence.
    local one = assert(policy.select(request({s}, {count = 1})))
    assert(#one.candidates == 1 and one.candidates[1].x == first.candidates[1].x and one.candidates[1].z == first.candidates[1].z)
end)

test('local randomness never reads or changes math.random', function()
    math.randomseed(12345)
    local expected = {math.random(), math.random(), math.random()}
    math.randomseed(12345)
    assert(policy.select(request({town('auto:4:4', 120, 0, {placed_exit({x=1, z=0}, 'flat', 2, 160, 0)})})))
    local actual = {math.random(), math.random(), math.random()}
    for i = 1, 3 do assert(actual[i] == expected[i], 'global sequence moved at ' .. i) end
end)

test('invalid requests and caps are rejected before any selection', function()
    local s = {town('auto:4:4', 120, 0, {placed_exit({x=1, z=0}, 'flat', 2, 160, 0)})}
    -- Build each broken request explicitly: nil fields cannot be expressed as overrides.
    local function broken(field, value) local r = request(s); r[field] = value; return r end
    local cases = {
        function() return policy.select(nil) end,
        function() return policy.select(broken('requester', nil)) end,
        function() return policy.select(broken('requester', {x = 0/0, z = 0})) end,
        function() return policy.select(broken('world_seed', nil)) end,
        function() return policy.select(broken('world_seed', '')) end,
        function() return policy.select(broken('world_seed', 1.5)) end,
        function() return policy.select(broken('settlements', nil)) end,
        function() return policy.select(broken('exit', nil)) end,
        function() return policy.select(broken('count', 0)) end,
        function() return policy.select(broken('count', 5)) end,
        function() return policy.select(broken('count', 2.5)) end,
    }
    for i, call in ipairs(cases) do
        local r, e = call()
        assert(not r and e.code == 'invalid_request', i)
    end
end)

test('realistic 64-bit mapgen seeds are kept as text and give reproducible targets', function()
    local s = {town('auto:4:4', 120, 0, {placed_exit({x=1, z=0}, 'flat', 2, 160, 0)})}
    local seeds = {'-8335498217344751253', '9223372036854775807', '-9223372036854775808', '18446744073709551615', '4242'}
    local seen = {}
    for _, seed in ipairs(seeds) do
        local first = assert(policy.select(request(s, {world_seed = seed})), seed)
        local again = assert(policy.select(request(s, {world_seed = seed})), seed)
        assert(first.policy.seed == seed, 'seed is persisted verbatim')
        assert(same_targets(first.candidates, again.candidates), 'same seed, same targets: ' .. seed)
        local key = first.candidates[1].x .. ':' .. first.candidates[1].z
        assert(not seen[key], 'distinct seeds differ: ' .. seed)
        seen[key] = true
    end
    -- A number that a double holds exactly is the same identity as its text.
    local from_number = assert(policy.select(request(s, {world_seed = 4242})))
    assert(from_number.policy.seed == '4242' and same_targets(from_number.candidates,
        assert(policy.select(request(s, {world_seed = '4242'}))).candidates))
    -- Numbers beyond 2^53 cannot be exact, so they are refused rather than rounded.
    local r, e = policy.select(request(s, {world_seed = 2 ^ 60}))
    assert(not r and e.code == 'invalid_request')
    for _, bad in ipairs({'', 'a|b', string.rep('9', 65)}) do
        r, e = policy.select(request(s, {world_seed = bad}))
        assert(not r and e.code == 'invalid_request', bad)
    end
end)

test('no candidate inside the source settlement or outside the bounds yields no_target', function()
    local s = town('auto:4:4', 120, 0, {placed_exit({x=1, z=0}, 'flat', 2, 160, 0)}, 1000)
    local r, e = policy.select(request({s}))
    assert(not r and e.code == 'no_target' and e.settlement_id == 'auto:4:4' and e.exit_id == '+x:160:0')
    assert(e.draws == 64)
    local n = e.rejected
    assert(n.outside_bounds + n.in_settlement + n.too_far + n.duplicate == 64 and n.in_settlement > 0)
    assert(e.reason:find('inside the source settlement', 1, true))
end)

test('real Testlandia settlement: targets may lie in the outskirts belt outside the footprint', function()
    local e = placed_exit({x=1, z=0}, 'flat', 4, -273, 2554)
    while #e.profile > 4 do table.remove(e.profile) end; e.length = 4 -- the real exit is 4 long
    assert(e.id == '+x:-273:2554')
    local s = town('auto:-1:2', -326, 2556, {e}, 245)
    s.center.y = 15
    s.reservation = {min={x=-571, y=-112, z=2311}, max={x=-81, y=157, z=2801}}
    s.core = {x1=-431, z1=2423, x2=-279, z2=2634}
    s.structures = {{x1=-282, z1=2548, x2=-274, z2=2563}, {x1=-268, z1=2530, x2=-256, z2=2546},
        {x1=-269, z1=2457, x2=-257, z2=2473}, {x1=-248, z1=2601, x2=-241, z2=2609}, {x1=-283, z1=2630, x2=-276, z2=2637}}
    local r, err = policy.select(request({s}, {requester = {x = -326, z = 2556}}))
    assert(r, err and (err.code .. ': ' .. tostring(err.reason) .. tostring(err.skipped and err.skipped[1].reason)))
    assert(r.nominal.x == -268 and r.nominal.z == 2556)
    assert(#r.candidates >= 1)
    local res = r.descriptor.reservation
    for _, t in ipairs(r.candidates) do
        assert(t.x >= res.x1 and t.x <= res.x2 and t.z >= res.z1 and t.z <= res.z2, 'inside the belt')
        for _, f in ipairs(r.descriptor.footprint) do
            assert(not (t.x >= f.x1 and t.x <= f.x2 and t.z >= f.z1 and t.z <= f.z2), 'outside the footprint')
        end
    end
    -- The landing and the first connector steps are not inside any footprint rect.
    for x = -273, -264 do
        for z = 2554, 2557 do
            for _, f in ipairs(r.descriptor.footprint) do
                assert(not (x >= f.x1 and x <= f.x2 and z >= f.z1 and z <= f.z2), 'landing ' .. x .. ',' .. z)
            end
        end
    end
end)

-- Constructed (not recorded) recess: a +x exit at (100, 0) faces a core whose middle rows
-- (|z| <= 9) are open ground, not town. The outline leaves those rows out.
local RECESS_CORE = {x1=100, z1=-60, x2=260, z2=60}
local RECESS_OUTLINE = {{x1=100, z1=-60, x2=260, z2=-10}, {x1=100, z1=10, x2=260, z2=60}}
local function recess_town(outline)
    local s = town('auto:5:5', 100, 0, {placed_exit({x=1, z=0}, 'flat', 2, 100, 0)}, 160)
    s.core = RECESS_CORE; s.structures = {}; s.outline = outline
    return s
end
local function inside_any(rects, t)
    for _, r in ipairs(rects) do
        if t.x >= r.x1 and t.x <= r.x2 and t.z >= r.z1 and t.z <= r.z2 then return true end
    end
    return false
end
test('outward targets may lie in a recess that the published outline leaves out, and not without it', function()
    local r, err = policy.select(request({recess_town(RECESS_OUTLINE)}, {requester = {x = 60, z = 0}}))
    assert(r, err and (err.code .. ': ' .. tostring(err.reason)))
    local in_recess = 0
    for _, t in ipairs(r.candidates) do
        assert(not inside_any(RECESS_OUTLINE, t), 'inside the outline')
        if inside_any({RECESS_CORE}, t) then in_recess = in_recess + 1 end
    end
    assert(in_recess > 0, 'no candidate in the recess')
    -- Without an outline the same draws inside the core are refused: no target lies in the recess.
    local core_only = assert(policy.select(request({recess_town(nil)}, {requester = {x = 60, z = 0}})))
    for _, t in ipairs(core_only.candidates) do
        assert(not inside_any({RECESS_CORE}, t), 'inside the core without an outline')
    end
end)

test('separation limit is exact and rejects rather than clamps', function()
    local anchor, nominal = {x = 0, z = 0}, {x = 0, z = 0}
    assert(policy.within_separation(anchor, nominal, {x = 178, z = 0}))
    assert(not policy.within_separation(anchor, nominal, {x = 179, z = 0}))
    anchor, nominal = {x = 0, z = 0}, {x = 20, z = 0}
    assert(policy.within_separation(anchor, nominal, {x = 180, z = 0}))
    assert(not policy.within_separation(anchor, nominal, {x = 193, z = 0}))
end)

test('the persisted policy records the chosen inputs', function()
    local s = town('auto:4:4', 120, 0, {placed_exit({x=1, z=0}, 'flat', 2, 160, 0)})
    local r = assert(policy.select(request({s}, {requester = {x = 5, z = -3}})))
    local p = r.policy
    assert(p.version == 1 and p.seed == '4242' and p.radius == 512 and p.count == #r.candidates)
    assert(p.requester.x == 5 and p.requester.z == -3 and p.max_angle == 45)
    assert(p.nominal.x == r.nominal.x and p.nominal.z == r.nominal.z and p.direction.x == 1)
    assert(p.distance_range[1] == 64 and p.distance_range[2] == 128)
end)

local function with_source(map)
    return function(settlement, id)
        local desc, why = normalizer:exit(settlement, id)
        if desc and map[id] then desc.source = map[id] end
        return desc, why
    end
end

test('major gates are derived from the published exit source in one place', function()
    assert(policy.is_major_exit('wall_gatehouse') and policy.is_major_exit('street'))
    assert(not policy.is_major_exit('wall_postern') and not policy.is_major_exit('wall_opening'))
    assert(not policy.is_major_exit(nil) and not policy.is_major_exit('something_new'))
end)

test('every usable major gate is eligible in stable order; minor, unsupported and reserved exits are skipped with reasons', function()
    local s = town('auto:5:5', 200, 0, {
        placed_exit({x=1, z=0}, 'flat', 2, 240, 0),    -- +x:240:0 gatehouse, built
        placed_exit({x=-1, z=0}, 'flat', 2, 160, 0),   -- -x:160:0 gatehouse, open
        placed_exit({x=0, z=1}, 'flat', 2, 200, 40),   -- +z:200:40 postern
        placed_exit({x=0, z=-1}, 'flat', 2, 200, -40), -- -z:200:-40 street, open
        placed_exit({x=0, z=1}, 'flat', 2, 230, 40)})  -- +z:230:40 opening
    local sources = {['+x:240:0'] = 'wall_gatehouse', ['-x:160:0'] = 'wall_gatehouse', ['+z:200:40'] = 'wall_postern',
        ['-z:200:-40'] = 'street', ['+z:230:40'] = 'wall_opening'}
    local listed = assert(policy.exits({settlement = s, exit = with_source(sources),
        eligibility = states({['auto:5:5/+x:240:0'] = 'reserved'})}))
    assert(listed.published == 5 and #listed.eligible == 2 and #listed.skipped == 3)
    assert(listed.eligible[1].exit_id == '-x:160:0' and listed.eligible[2].exit_id == '-z:200:-40')
    assert(listed.eligible[1].descriptor.exit_id == '-x:160:0')
    local why = {}
    for _, item in ipairs(listed.skipped) do why[item.exit_id] = item end
    assert(why['+x:240:0'].state == 'reserved')
    assert(why['+z:200:40'].state == 'minor' and why['+z:200:40'].source == 'wall_postern' and why['+z:200:40'].reason)
    assert(why['+z:230:40'].state == 'minor' and why['+z:230:40'].source == 'wall_opening')
    -- Unsupported exits are reported distinctly, and nothing is selected for a settlement-less request.
    local u = assert(policy.exits({settlement = s, eligibility = states({}),
        exit = function() return nil, {reason = 'bad profile'} end}))
    assert(#u.eligible == 0 and #u.skipped == 5 and u.skipped[1].state == 'unsupported' and u.skipped[1].reason == 'bad profile')
    local bad, err = policy.exits({})
    assert(not bad and err.code == 'invalid_request')
end)

test('exit_id restricts selection to one exit and allows a minor one', function()
    local s = town('auto:5:5', 200, 0, {
        placed_exit({x=1, z=0}, 'flat', 2, 240, 0),    -- +x:240:0 gatehouse
        placed_exit({x=0, z=1}, 'flat', 2, 200, 40)})  -- +z:200:40 postern
    local sources = {['+x:240:0'] = 'wall_gatehouse', ['+z:200:40'] = 'wall_postern'}
    local req = request({s}, {exit = with_source(sources)})
    assert(assert(policy.select(req)).exit_id == '+x:240:0')
    req.exit_id = '+z:200:40'
    local chosen = assert(policy.select(req))
    assert(chosen.exit_id == '+z:200:40' and chosen.descriptor.source == 'wall_postern')
    req.exit_id = 'nope'
    local none, why = policy.select(req)
    assert(not none and why.code == 'no_usable_exit')
    local listed = assert(policy.exits({settlement = s, exit = with_source(sources), eligibility = states({}), exit_id = '+x:240:0'}))
    assert(listed.published == 2 and #listed.eligible == 1 and #listed.skipped == 0)
    req.exit_id = 5
    local bad, err = policy.select(req)
    assert(not bad and err.code == 'invalid_request')
end)

test('successive selections walk through the gates as each one is built, then fall through', function()
    local s = town('auto:5:5', 200, 0, {
        placed_exit({x=1, z=0}, 'flat', 2, 240, 0),
        placed_exit({x=-1, z=0}, 'flat', 2, 160, 0),
        placed_exit({x=0, z=1}, 'flat', 2, 200, 40)})
    local map, order = {}, {}
    for round = 1, 3 do
        local chosen = assert(policy.select(request({s}, {eligibility = states(map)})), round)
        order[#order + 1] = chosen.exit_id
        map['auto:5:5/'..chosen.exit_id] = 'reserved'
    end
    assert(order[1] == '+x:240:0' and order[2] == '+z:200:40' and order[3] == '-x:160:0', table.concat(order, ','))
    local none, err = policy.select(request({s}, {eligibility = states(map)}))
    assert(not none and err.code == 'no_usable_exit' and #err.skipped == 3 and err.reason:find('eligible major gate', 1, true))
end)

test('a settlement whose only exits are minor is skipped in favour of the next settlement', function()
    local near = town('auto:1:0', 100, 0, {placed_exit({x=1, z=0}, 'flat', 2, 140, 0)})
    local far = town('auto:2:0', 200, 0, {placed_exit({x=1, z=0}, 'flat', 2, 240, 0)})
    local exit_fn = with_source({['+x:140:0'] = 'wall_postern'})
    local chosen = assert(policy.select(request({near, far}, {exit = exit_fn})))
    assert(chosen.settlement_id == 'auto:2:0')
    local none, err = policy.select(request({near}, {exit = exit_fn}))
    assert(not none and err.code == 'no_usable_exit' and err.skipped[1].state == 'minor')
end)

-- Assigned directions. Letters follow N=(0,+1), E=(+1,0), S=(0,-1), W=(-1,0).
local LETTER = {N = {x=0, z=1}, E = {x=1, z=0}, S = {x=0, z=-1}, W = {x=-1, z=0}}
local LETTER_OF = {['1,0'] = 'E', ['-1,0'] = 'W', ['0,1'] = 'N', ['0,-1'] = 'S'}
local function vec(letter) return {x = LETTER[letter].x, z = LETTER[letter].z} end
local function is_vec(v, letter) return v.x == LETTER[letter].x and v.z == LETTER[letter].z end
local function exit_at(d, kind, width)
    return placed_exit(d, kind, width, -120, -40)
end
local function assigned_town(e)
    return town('auto:-4:-1', -120, -40, {e}, 80)
end
local function assigned_request(s, overrides)
    return request({s}, overrides)
end

test('aligned assigned direction matches the unassigned request exactly and keeps its pinned output', function()
    -- Pinned from the pre-turn policy: exit facing E, world seed '1', one target.
    local e = exit_at({x=1, z=0}, 'flat', 2)
    local pinned = assert(policy.select(assigned_request(assigned_town(e), {world_seed = '1', count = 1})))
    assert(pinned.candidates[1].x == -19 and pinned.candidates[1].z == -47 and pinned.policy.draws == 2, 'pinned target')
    assert(pinned.policy.relation == 'aligned' and is_vec(pinned.policy.assigned, 'E'))
    for _, d in ipairs(DIRS) do
        local letter = LETTER_OF[d.x .. ',' .. d.z]
        for _, kind in ipairs({'flat', 'down', 'up'}) do
            for _, seed in ipairs({'1', '77'}) do
                for _, count in ipairs({1, 4}) do
                    local s = assigned_town(exit_at(d, kind, 4))
                    local none = assert(policy.select(assigned_request(s, {world_seed = seed, count = count})))
                    local same = assert(policy.select(assigned_request(s, {world_seed = seed, count = count, assigned = vec(letter)})))
                    assert(none.policy.seed == same.policy.seed and none.policy.draws == same.policy.draws, 'draws')
                    assert(#none.candidates == #same.candidates and same_targets(none.candidates, same.candidates), 'targets')
                    assert(same.policy.relation == 'aligned' and is_vec(same.policy.assigned, letter))
                end
            end
        end
    end
end)

-- Independent oracle for a turn target: measured from the exit direction d
-- toward the assigned unit vector a, with floating point angles, not the
-- production integer tests.
local function turn_oracle(desc, nominal, t, d, a)
    local vx, vz = t.x - nominal.x, t.z - nominal.z
    local len = math.sqrt(vx * vx + vz * vz)
    assert(len >= 64 - 1e-9 and len <= 128 + 1e-9, 'distance ' .. len)
    local across = vx * a.x + vz * a.z
    assert(across > 0, 'on the assigned side')
    local angle = math.deg(math.acos((vx * d.x + vz * d.z) / len))
    assert(angle >= 45 - 1e-9 and angle <= 80 + 1e-9, 'sector angle ' .. angle)
    for _, f in ipairs(desc.footprint) do
        assert(not (t.x >= f.x1 and t.x <= f.x2 and t.z >= f.z1 and t.z <= f.z2), 'outside the footprint')
    end
    local rx, rz = t.x - desc.anchor.x, t.z - desc.anchor.z
    assert(rx * rx + rz * rz <= 192 * 192, 'requested separation')
    assert(len + 11 + 3 <= 192, 'resolved separation bound')
end

test('turn targets lie in the 45-80 degree sector toward the assigned side, outside the footprint and within separation', function()
    local checked, seen_perpendicular = 0, 0
    for _, d in ipairs(DIRS) do
        local exit_letter = LETTER_OF[d.x .. ',' .. d.z]
        for letter, a in pairs(LETTER) do
            if a.x * d.x + a.z * d.z == 0 then
                seen_perpendicular = seen_perpendicular + 1
                for _, kind in ipairs({'flat', 'down', 'up'}) do
                    for _, width in ipairs({2, 4}) do
                        for _, seed in ipairs({'1', '77', '4242'}) do
                            local s = assigned_town(exit_at(d, kind, width))
                            local r = assert(policy.select(assigned_request(s, {world_seed = seed, assigned = vec(letter)})))
                            assert(r.policy.relation == 'turn' and is_vec(r.policy.assigned, letter), exit_letter .. '->' .. letter)
                            assert(#r.candidates >= 1 and #r.candidates <= 4)
                            local nominal = nominal_of(r.descriptor)
                            assert(r.nominal.x == nominal.x and r.nominal.z == nominal.z)
                            for _, t in ipairs(r.candidates) do
                                turn_oracle(r.descriptor, nominal, t, d, a)
                                checked = checked + 1
                            end
                        end
                    end
                end
            end
        end
    end
    assert(seen_perpendicular == 8 and checked >= 40, checked)
end)

test('turn draws use their own seed text: a different turn direction gives different targets', function()
    local s = assigned_town(exit_at({x=1, z=0}, 'flat', 2))
    local north = assert(policy.select(assigned_request(s, {assigned = vec('N')})))
    local south = assert(policy.select(assigned_request(s, {assigned = vec('S')})))
    local aligned = assert(policy.select(assigned_request(s)))
    assert(not same_targets(north.candidates, south.candidates), 'N and S turns differ')
    assert(not same_targets(north.candidates, aligned.candidates), 'turn differs from aligned')
    local again = assert(policy.select(assigned_request(s, {assigned = vec('N')})))
    assert(same_targets(north.candidates, again.candidates), 'turn is reproducible')
end)

test('an assigned direction opposite the exit facing is refused with opposite_direction', function()
    for _, d in ipairs(DIRS) do
        local opposite = LETTER_OF[d.x .. ',' .. d.z] == 'E' and 'W' or LETTER_OF[d.x .. ',' .. d.z] == 'W' and 'E'
            or LETTER_OF[d.x .. ',' .. d.z] == 'N' and 'S' or 'N'
        assert(LETTER[opposite].x == -d.x and LETTER[opposite].z == -d.z, 'opposite letter')
        local e = exit_at(d, 'flat', 2)
        local result, err = policy.select(assigned_request(assigned_town(e), {assigned = vec(opposite)}))
        assert(not result and err.code == 'opposite_direction', opposite)
        assert(is_vec(err.assigned, opposite) and err.exit_id == e.id and err.settlement_id == 'auto:-4:-1')
    end
end)

test('an unknown assigned value is an invalid request', function()
    local s = assigned_town(exit_at({x=1, z=0}, 'flat', 2))
    -- Letters are not accepted on input; only cardinal unit vectors are.
    for _, bad in ipairs({'N', 0, {x = 1, z = 1}, {x = 0, z = 0}, {x = 2, z = 0}, {x = 0}, {x = 0.5, z = 0}}) do
        local result, err = policy.select(assigned_request(s, {assigned = bad}))
        assert(not result and err.code == 'invalid_request', tostring(bad))
    end
end)

test('the persisted policy carries assigned, relation and the turn sector', function()
    local s = assigned_town(exit_at({x=1, z=0}, 'flat', 2))
    local turn = assert(policy.select(assigned_request(s, {assigned = vec('N')})))
    assert(is_vec(turn.policy.assigned, 'N') and turn.policy.relation == 'turn')
    assert(turn.policy.turn_angle_range[1] == 45 and turn.policy.turn_angle_range[2] == 80)
    assert(turn.policy.turn_angle_range[1] == policy.TURN_MIN_ANGLE and turn.policy.turn_angle_range[2] == policy.TURN_MAX_ANGLE)
    local aligned = assert(policy.select(assigned_request(s)))
    assert(is_vec(aligned.policy.assigned, 'E') and aligned.policy.relation == 'aligned')
    assert(aligned.policy.turn_angle_range[2] == 80 and aligned.policy.max_angle == 45)
end)

print('ok - ' .. count .. ' outward selection policy tests')
