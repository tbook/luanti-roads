-- SPDX-License-Identifier: GPL-3.0-or-later
-- Village spawn spacing gate (#228) over injected lookups.
local spacing = dofile('src/village_spawn_spacing.lua')
local count = 0
local function test(name, f)
    local ok, err = pcall(f)
    if not ok then error('village spawn spacing ' .. name .. ': ' .. tostring(err)) end
    count = count + 1
end

local E = {x = 1000, y = 20, z = -500}
local function rec(dx, dz) return {bell = {x = E.x + dx, y = 20, z = E.z + dz}} end
local function settlement(dx, dz, id) return {id = id or 's', center = {x = E.x + dx, y = 20, z = E.z + dz}} end
local function rect_item(kind, id, dx, dz, half)
    return {kind = kind, id = id, state = 'building',
        rects = {{x1 = E.x + dx - half, z1 = E.z + dz - half, x2 = E.x + dx + half, z2 = E.z + dz + half}}}
end

-- opts: records/vinfo/verr, towns (false = absent), list/linfo/lerr, items/eerr, spawned = {key = entry}
local function gate_for(opts)
    local entries = opts.spawned or {}
    local store = {
        keys = function(_, state)
            local out = {}
            for k, e in pairs(entries) do if e.state == state then out[#out + 1] = k end end
            table.sort(out); return out
        end,
        get = function(_, k) return entries[k] end}
    local towns = {
        scan = function(_, pos, radius)
            if opts.lerr then return nil, {code = 'towns_unavailable', reason = 'down'} end
            return opts.list or {}, opts.linfo or {truncation = 'none'}
        end,
        exclusions = function(_, rect)
            if opts.eerr then return nil, {code = 'towns_unavailable', reason = 'too many'} end
            return opts.items or {}
        end}
    return spacing.new({store = store, towns = towns,
        towns_present = function() return opts.towns ~= false end,
        villages = function(pos, radius, limit)
            assert(radius == 150 and limit == 50 and pos.x == E.x)
            if opts.verr then return nil, {code = 'village_unavailable', reason = 'gone'} end
            return opts.records or {}, opts.vinfo or {truncation = 'none', skipped = 0}
        end})
end
local function allowed(opts) return (gate_for(opts)({pos = E})) end

test('nothing nearby allows the spawn', function() assert(allowed({})) end)

test('a village bell is refused just inside 150 and allowed at 150', function()
    assert(not allowed({records = {rec(149, 0)}}))
    assert(allowed({records = {rec(150, 0)}}))
    assert(not allowed({records = {rec(0, -149)}}))
    assert(allowed({records = {rec(106, 106)}}) == false) -- 149.9 diagonally
    assert(allowed({records = {rec(107, 107)}}))          -- 151.3
end)

test('Living Villages truncated, skipped or failed refuses', function()
    assert(not allowed({vinfo = {truncation = 'truncated', skipped = 0}}))
    assert(not allowed({vinfo = {truncation = 'none', skipped = 1}}))
    local ok, why = gate_for({verr = true})({pos = E})
    assert(not ok and why:find('unavailable'))
end)

test('a finished Towns settlement is measured from its centre', function()
    assert(not allowed({list = {settlement(-149, 0)}}))
    assert(allowed({list = {settlement(-150, 0)}}))
end)

test('a building town or possible site is measured from the middle of its exclusion', function()
    assert(not allowed({items = {rect_item('settlement', 'b', 100, 100, 30)}})) -- centre 141 away
    assert(allowed({items = {rect_item('settlement', 'b', 120, 120, 30)}}))     -- centre 170 away
    assert(not allowed({items = {rect_item('candidate', 'c', 0, 149, 80)}}))
    assert(allowed({items = {rect_item('candidate', 'c', 0, 150, 80)}}))
    -- A big rect that merely overlaps the search area does not count unless its middle is near.
    assert(allowed({items = {rect_item('candidate', 'c', 240, 0, 100)}}))
end)

test('a finished settlement is not counted twice through its exclusions', function()
    local s = settlement(200, 0, 'done')
    local item = rect_item('settlement', 'done', 0, 0, 10) -- would be near, but the settlement list rules
    item.state = 'complete'
    assert(allowed({list = {s}, items = {item}}))
    -- An unsupported complete town missing from the list falls back to its exclusion.
    assert(not allowed({list = {}, items = {item}}))
end)

test('Towns lookups that fail or are incomplete refuse; absent Towns is skipped', function()
    assert(not allowed({lerr = true}))
    assert(not allowed({linfo = {truncation = 'possible'}}))
    assert(not allowed({eerr = true}))
    assert(allowed({towns = false, lerr = true, eerr = true, items = {rect_item('candidate', 'c', 0, 0, 5)}}))
end)

test('villages already spawned count by tower origin, but not an attempt still planning', function()
    local function e(state, dx) return {state = state, centre = {x = E.x + dx, y = 0, z = E.z}, tower_origin = {x = E.x + dx, y = 0, z = E.z}} end
    for _, state in ipairs({'building', 'pending', 'published'}) do
        assert(not allowed({spawned = {a = e(state, 149)}}), state)
        assert(allowed({spawned = {a = e(state, 150)}}), state)
    end
    assert(allowed({spawned = {a = {state = 'planning', centre = {x = E.x, y = 0, z = E.z}}}}))
    assert(allowed({spawned = {a = e('failed', 10)}}))
end)

print('ok - ' .. count .. ' village spawn spacing tests')
