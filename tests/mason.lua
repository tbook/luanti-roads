-- SPDX-License-Identifier: GPL-3.0-or-later
-- Working masons (#126): pure planning in src/mason.lua. No engine calls.
local mason = dofile('src/mason.lua')
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('mason '..name..': '..tostring(err)) end
    count = count + 1
end

local function road(id, state, x, z, revision, preferred)
    return {road_id = id, state = state, endpoint = {x = x, y = 4, z = z},
        preferred = preferred or {x = 1, z = 0}, revision = revision or 1}
end
local function at(x, y, z) return {x = x, y = y or 4, z = z or 0} end
local function ids(list)
    local out = {}
    for i, v in ipairs(list) do out[i] = type(v) == 'table' and v.road_id or v end
    return table.concat(out, ',')
end
local function has(list, id)
    for _, v in ipairs(list) do if v == id then return true end end
    return false
end
local function live_for(plan_desired)
    -- A current map that exactly matches a plan's desired entries.
    local current = {}
    for _, e in ipairs(plan_desired) do
        current[e.road_id] = {pos = e.pos, revision = e.revision, facing = e.facing}
    end
    return current
end

test('in-progress states get a mason, other states do not', function()
    local players = {at(0, 4, 0)}
    for _, state in ipairs({'open', 'planning', 'building'}) do
        local plan = mason.plan({road('growth:a', state, 3, 0)}, players, {})
        assert(#plan.desired == 1 and plan.desired[1].road_id == 'growth:a', state .. ' should be desired')
        assert(ids(plan.spawn) == 'growth:a', state .. ' should spawn')
    end
    for _, state in ipairs({'stopped', 'uncertain', 'retired', 'connected', 'terminal'}) do
        local plan = mason.plan({road('growth:a', state, 3, 0)}, players, {})
        assert(#plan.desired == 0 and #plan.spawn == 0, state .. ' should have no mason')
    end
end)

test('a mason stands on top of the endpoint and faces the preferred direction', function()
    local plan = mason.plan({road('growth:a', 'open', 3, -2, 1, {x = 0, z = -1})}, {at(3, 4, -2)}, {})
    local e = plan.desired[1]
    assert(e.pos.x == 3 and e.pos.y == 4.5 and e.pos.z == -2)
    assert(e.facing.x == 0 and e.facing.z == -1)
end)

test('busy work flag is set only while planning or building', function()
    local players = {at(0, 4, 0)}
    local roads = {road('growth:a', 'open', 1, 0), road('growth:b', 'planning', 2, 0),
        road('growth:c', 'building', 3, 0)}
    local plan = mason.plan(roads, players, {})
    local busy = {}
    for _, e in ipairs(plan.desired) do busy[e.road_id] = e.busy end
    assert(busy['growth:a'] == false and busy['growth:b'] == true and busy['growth:c'] == true)
end)

test('horizontal proximity is inclusive at 64 nodes and excludes beyond', function()
    local r = {road('growth:a', 'open', 0, 0)}
    assert(#mason.plan(r, {at(64, 4, 0)}, {}).desired == 1, 'x=64 should be in range')
    assert(#mason.plan(r, {at(65, 4, 0)}, {}).desired == 0, 'x=65 should be out of range')
    assert(#mason.plan(r, {at(45, 4, 46)}, {}).desired == 0, 'diagonal 45,46 is past 64 nodes')
    assert(#mason.plan(r, {at(40, 4, 48)}, {}).desired == 1, 'diagonal 40,48 is within 64 nodes')
end)

test('vertical proximity is inclusive at 32 nodes and excludes beyond', function()
    -- The mason stands at endpoint y + 0.5 = 4.5, so feet at 36.5 are exactly 32 above it.
    local r = {road('growth:a', 'open', 0, 0)}
    assert(#mason.plan(r, {at(0, 36.5, 0)}, {}).desired == 1, 'dy=32 should be in range')
    assert(#mason.plan(r, {at(0, 37.5, 0)}, {}).desired == 0, 'dy=33 should be out of range')
    assert(#mason.plan(r, {at(0, -27.5, 0)}, {}).desired == 1, 'dy=-32 should be in range')
    assert(#mason.plan(r, {at(0, -28.5, 0)}, {}).desired == 0, 'dy=-33 should be out of range')
end)

test('no players means no masons, and remove drops live masons', function()
    local r = {road('growth:a', 'open', 0, 0)}
    local plan = mason.plan(r, {}, {})
    assert(#plan.desired == 0 and #plan.spawn == 0)
    local current = {['growth:a'] = {pos = {x = 0, y = 4.5, z = 0}, revision = 1, facing = {x = 1, z = 0}}}
    plan = mason.plan(r, {}, current)
    assert(ids(plan.remove) == 'growth:a' and #plan.desired == 0)
end)

test('the cap is 16 and the nearest roads win, with ties broken by road id', function()
    local roads = {}
    for i = 1, 20 do roads[#roads + 1] = road(string.format('growth:%02d', i), 'open', i, 0) end
    local plan = mason.plan(roads, {at(0, 4, 0)}, {})
    assert(#plan.desired == 16, 'expected cap of 16, got ' .. #plan.desired)
    assert(plan.desired[1].road_id == 'growth:01' and plan.desired[16].road_id == 'growth:16')
    assert(not has(plan.spawn, 'growth:17') and #plan.spawn == 16)

    -- Equal distance: the lower road id comes first.
    plan = mason.plan({road('growth:z', 'open', 2, 0), road('growth:a', 'open', -2, 0)}, {at(0, 4, 0)}, {})
    assert(plan.desired[1].road_id == 'growth:a' and plan.desired[2].road_id == 'growth:z')
end)

test('a mason beyond the cap is removed even when it was live', function()
    local roads, current = {}, {}
    for i = 1, 20 do
        roads[#roads + 1] = road(string.format('growth:%02d', i), 'open', i, 0)
        current[string.format('growth:%02d', i)] = {pos = {x = i, y = 4.5, z = 0}, revision = 1, facing = {x = 1, z = 0}}
    end
    local plan = mason.plan(roads, {at(0, 4, 0)}, current)
    assert(ids(plan.remove) == 'growth:17,growth:18,growth:19,growth:20', ids(plan.remove))
    assert(#plan.move == 0 and #plan.spawn == 0)
end)

test('one player in range is enough, whichever other players are far away', function()
    local roads = {road('growth:a', 'open', 0, 0), road('growth:b', 'open', 100, 0)}
    local plan = mason.plan(roads, {at(-200, 4, 0), at(100, 4, 0)}, {})
    assert(#plan.desired == 1 and plan.desired[1].road_id == 'growth:b')
end)

test('a new endpoint revision moves the live mason', function()
    local current = {['growth:a'] = {pos = {x = 3, y = 4.5, z = 0}, revision = 1, facing = {x = 1, z = 0}}}
    local plan = mason.plan({road('growth:a', 'open', 3, 0, 2)}, {at(0, 4, 0)}, current)
    assert(ids(plan.move) == 'growth:a' and #plan.spawn == 0 and #plan.remove == 0)
    assert(plan.desired[1].revision == 2)
end)

test('a moved endpoint at the same revision also moves the live mason', function()
    local current = {['growth:a'] = {pos = {x = 3, y = 4.5, z = 0}, revision = 1, facing = {x = 1, z = 0}}}
    local plan = mason.plan({road('growth:a', 'open', 4, 0, 1)}, {at(0, 4, 0)}, current)
    assert(ids(plan.move) == 'growth:a')
end)

test('a turned preferred direction moves the live mason', function()
    local current = {['growth:a'] = {pos = {x = 3, y = 4.5, z = 0}, revision = 1, facing = {x = 1, z = 0}}}
    local plan = mason.plan({road('growth:a', 'open', 3, 0, 1, {x = 0, z = 1})}, {at(0, 4, 0)}, current)
    assert(ids(plan.move) == 'growth:a')
end)

test('an unchanged live mason is neither spawned, moved nor removed', function()
    local r = {road('growth:a', 'planning', 3, 0, 1)}
    local players = {at(0, 4, 0)}
    local first = mason.plan(r, players, {})
    local plan = mason.plan(r, players, live_for(first.desired))
    assert(#plan.spawn == 0 and #plan.move == 0 and #plan.remove == 0)
    assert(#plan.desired == 1 and plan.desired[1].busy == true)
end)

test('a state change away from in-progress removes the live mason', function()
    local current = {['growth:a'] = {pos = {x = 3, y = 4.5, z = 0}, revision = 1, facing = {x = 1, z = 0}}}
    for _, state in ipairs({'stopped', 'uncertain', 'retired', 'connected', 'terminal'}) do
        local plan = mason.plan({road('growth:a', state, 3, 0)}, {at(0, 4, 0)}, current)
        assert(ids(plan.remove) == 'growth:a', state .. ' should remove')
        assert(#plan.desired == 0 and #plan.spawn == 0 and #plan.move == 0, state)
    end
end)

test('a live mason whose road is gone is removed', function()
    local current = {['growth:gone'] = {pos = {x = 3, y = 4.5, z = 0}, revision = 1, facing = {x = 1, z = 0}}}
    local plan = mason.plan({}, {at(0, 4, 0)}, current)
    assert(ids(plan.remove) == 'growth:gone')
end)

test('the plan is deterministic and independent of input order', function()
    local roads, players = {}, {}
    for i = 1, 25 do roads[#roads + 1] = road(string.format('growth:%02d', i), i % 3 == 0 and 'planning' or 'open', (i * 7) % 30, (i * 5) % 20) end
    for i = 1, 4 do players[#players + 1] = at(i * 3, 4, i * 2) end
    local a = mason.plan(roads, players, {})
    local b = mason.plan(roads, players, {})
    local reversed, rplayers = {}, {}
    for i = #roads, 1, -1 do reversed[#reversed + 1] = roads[i] end
    for i = #players, 1, -1 do rplayers[#rplayers + 1] = players[i] end
    local c = mason.plan(reversed, rplayers, {})
    assert(#a.desired > 0 and #a.desired <= 16)
    assert(#a.desired == #b.desired and #a.desired == #c.desired)
    for i = 1, #a.desired do
        assert(a.desired[i].road_id == b.desired[i].road_id and a.desired[i].road_id == c.desired[i].road_id)
    end
    assert(ids(a.spawn) == ids(c.spawn))
end)

test('invalid or duplicate road rows are ignored', function()
    local roads = {
        {road_id = 'growth:bad-pref', state = 'open', endpoint = {x = 1, y = 4, z = 0}, preferred = {x = 1, z = 1}, revision = 1},
        {road_id = 'growth:no-endpoint', state = 'open', preferred = {x = 1, z = 0}, revision = 1},
        {road_id = 'growth:nan', state = 'open', endpoint = {x = 0 / 0, y = 4, z = 0}, preferred = {x = 1, z = 0}, revision = 1},
        road('growth:dup', 'open', 2, 0), road('growth:dup', 'open', 5, 0),
        'not a road',
    }
    local plan = mason.plan(roads, {at(0, 4, 0)}, {})
    assert(#plan.desired == 1 and plan.desired[1].road_id == 'growth:dup' and plan.desired[1].pos.x == 2)
end)

print('ok - ' .. count .. ' working mason tests')
