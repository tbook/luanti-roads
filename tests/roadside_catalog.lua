-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside catalog loader and weighted pick (#193).
local catalog = dofile('src/roadside_catalog.lua')
local count = 0
local function test(name, f) local ok, err = pcall(f); if not ok then error(name .. ': ' .. tostring(err)) end count = count + 1 end

local function entry(id, overrides)
    local e = {id = id, class = id, weight = 1, path = id .. '.mts', data_path = id .. '.lua',
        size = {x = 5, y = 4, z = 6}, ground_offset = 0, entrance = {x = 2, y = 1, z = 0}, entrance_kind = 'door'}
    -- A false override removes the field.
    for k, v in pairs(overrides or {}) do if v == false then e[k] = nil else e[k] = v end end
    return e
end
-- Every file exists unless listed in `missing`.
local function exists_except(missing)
    return function(path) return not missing[path] end
end
local function ids(list)
    local out = {}
    for i, e in ipairs(list) do out[i] = e.id end
    return table.concat(out, ',')
end

test('keeps good entries sorted by id and drops bad ones with a reason', function()
    local logs = {}
    local entries = {
        zeta = entry('zeta'),
        alpha = entry('alpha', {weight = 2}),
        farm = entry('farm', {entrance = false, entrance_kind = 'object'}),
        nosize = entry('nosize', {size = {x = 5, y = 4}}),
        big = entry('big', {size = {x = 25, y = 4, z = 4}}),
        edge = entry('edge', {size = {x = 24, y = 24, z = 24}}),
        noclass = entry('noclass', {class = false}),
        heavy = entry('heavy', {weight = 0}),
        halfweight = entry('halfweight', {weight = 1.5}),
        badkind = entry('badkind', {entrance_kind = 'window'}),
        noentrance = entry('noentrance', {entrance = false}),
        missing = entry('missing'),
    }
    local out = catalog.load(entries, {
        exists = exists_except({['missing.mts'] = true}),
        log = function(m) logs[#logs + 1] = m end,
    })
    assert(ids(out) == 'alpha,edge,farm,zeta', ids(out))
    assert(out[1].weight == 2 and out[1].id == 'alpha')
    assert(entries.alpha.id == 'alpha' and entries.alpha ~= out[1], 'input must not be mutated')
    -- Logged in id order.
    local expected = {
        {'badkind', 'bad entrance'}, {'big', 'bad size'}, {'halfweight', 'bad weight'},
        {'heavy', 'bad weight'}, {'missing', 'missing file'}, {'noclass', 'no class'},
        {'noentrance', 'bad entrance'}, {'nosize', 'bad size'},
    }
    assert(#logs == #expected, 'one log line per dropped entry, got ' .. #logs)
    for i, pair in ipairs(expected) do
        assert(logs[i] == '[roads] roadside building ' .. pair[1] .. ' dropped: ' .. pair[2], logs[i])
    end
end)

test('a missing sidecar file drops the entry', function()
    local out = catalog.load({hut = entry('hut')}, {
        exists = exists_except({['hut.lua'] = true}), sidecar = function() return {} end,
    })
    assert(#out == 0)
end)

test('sidecar required nodes must all be registered when a predicate is given', function()
    local sidecars = {
        ['ok.lua'] = {required_nodes = {'mcl_core:dirt', 'mcl_core:cobble'}},
        ['bad.lua'] = {required_nodes = {'mcl_core:dirt', 'nope:node'}},
        ['none.lua'] = {},
        ['broken.lua'] = nil,
    }
    local registered = {['mcl_core:dirt'] = true, ['mcl_core:cobble'] = true}
    local logs = {}
    local out = catalog.load({
        ok = entry('ok', {data_path = 'ok.lua'}),
        bad = entry('bad', {data_path = 'bad.lua'}),
        none = entry('none', {data_path = 'none.lua'}),
        broken = entry('broken', {data_path = 'broken.lua'}),
    }, {
        exists = function() return true end,
        sidecar = function(path) return sidecars[path] end,
        registered = function(name) return registered[name] == true end,
        log = function(m) logs[#logs + 1] = m end,
    })
    assert(ids(out) == 'none,ok', ids(out))
    assert(#logs == 2)
    assert(logs[1]:find('unregistered node nope:node', 1, true), logs[1])
    assert(logs[2]:find('unreadable sidecar', 1, true), logs[2])
end)

test('without a sidecar or registered predicate the node check is skipped', function()
    local out = catalog.load({hut = entry('hut')}, {exists = function() return true end})
    assert(#out == 1)
    local out2 = catalog.load({hut = entry('hut')}, {
        exists = function() return true end, sidecar = function() return {required_nodes = {'x:y'}} end})
    assert(#out2 == 1)
end)

test('load requires an exists predicate', function()
    assert(not pcall(catalog.load, {}, {}))
end)

test('pick is weighted and deterministic', function()
    local list = catalog.load({
        hut = entry('hut', {weight = 3}),
        farm = entry('farm', {weight = 1, entrance = false, entrance_kind = 'object'}),
    }, {exists = function() return true end})
    assert(ids(list) == 'farm,hut')
    local counts = {farm = 0, hut = 0}
    for h = 0, 3999 do
        local a = catalog.pick(list, h)
        assert(a == catalog.pick(list, h), 'same hash, same entry')
        counts[a.id] = counts[a.id] + 1
    end
    assert(counts.farm == 1000 and counts.hut == 3000, counts.farm .. '/' .. counts.hut)
    assert(catalog.pick(list, 0).id == 'farm')
    assert(catalog.pick(list, 1).id == 'hut')
    assert(catalog.pick(list, 4).id == 'farm')
    assert(catalog.pick(list, -1).id == 'hut', 'negative hash stays in range')
    assert(catalog.pick(list, 2.7).id == 'hut', 'fractional hash uses its integer part')
end)

test('pick returns nil for an empty list', function()
    assert(catalog.pick({}, 5) == nil)
end)

test('a non-zero ground_offset drops the entry with a reason (#213)', function()
    local logs = {}
    local out = catalog.load({
        flat = entry('flat'),
        raised = entry('raised', {ground_offset = 1}),
        sunk = entry('sunk', {ground_offset = -2}),
    }, {exists = function() return true end, log = function(m) logs[#logs + 1] = m end})
    assert(ids(out) == 'flat', ids(out))
    assert(#logs == 2)
    assert(logs[1] == '[roads] roadside building raised dropped: non-zero ground_offset', logs[1])
    assert(logs[2] == '[roads] roadside building sunk dropped: non-zero ground_offset', logs[2])
end)

test('merge keeps the primary entry on a duplicate id and logs it (#213)', function()
    local logs = {}
    local primary = {hut = entry('hut', {weight = 3}), farm = entry('farm')}
    local secondary = {hut = entry('hut', {weight = 9}), inn = entry('inn', {weight = 2})}
    local merged = catalog.merge(primary, secondary, function(m) logs[#logs + 1] = m end)
    assert(merged.hut.weight == 3, 'primary hut wins')
    assert(merged.inn.weight == 2 and merged.farm ~= nil)
    assert(primary.inn == nil and secondary.hut.weight == 9, 'inputs are not changed')
    assert(#logs == 1 and logs[1] == '[roads] roadside building hut from the workshop ignored: duplicate id', logs[1])
    assert(ids(catalog.load(merged, {exists = function() return true end})) == 'farm,hut,inn')
    -- A missing secondary is fine.
    assert(catalog.merge(primary, nil).hut ~= nil)
end)

test('the shipped roadside catalog loads with its files and sidecars', function()
    local function exists(path)
        local f = io.open(path, 'rb')
        if f then f:close() return true end
        return false
    end
    local entries = dofile('schematics/roadside/catalog.lua')
    local out = catalog.load(entries, {
        exists = exists,
        sidecar = function(path)
            local ok, sidecar = pcall(dofile, path)
            if ok and type(sidecar) == 'table' then return sidecar end
            return nil
        end,
        log = function(m) error(m) end,
    })
    assert(ids(out) == 'farm,hut', ids(out))
    local hut, farm = out[2], out[1]
    assert(hut.class == 'hut' and hut.weight == 3 and hut.size.x == 9 and hut.size.y == 9 and hut.size.z == 8)
    assert(hut.entrance_kind == 'door' and hut.entrance.z == 2)
    assert(farm.class == 'farm' and farm.weight == 1 and farm.size.x == 17 and farm.size.y == 2 and farm.size.z == 13)
    assert(farm.entrance_kind == 'object' and farm.entrance == nil)
end)

-- #217: init.lua merges the exported Towns workshop catalog with the hand-written one.
test('the shipped catalogs merge to five placeable entries (#217)', function()
    local function exists(path)
        local f = io.open(path, 'rb')
        if f then f:close() return true end
        return false
    end
    local logs = {}
    local merged = catalog.merge(dofile('schematics/roadside/catalog.lua'),
        dofile('schematics/roadside/workshop/catalog.lua'), function(m) logs[#logs + 1] = m end)
    assert(#logs == 0, logs[1])
    local out = catalog.load(merged, {
        exists = exists,
        sidecar = function(path)
            local ok, sidecar = pcall(dofile, path)
            if ok and type(sidecar) == 'table' then return sidecar end
            return nil
        end,
        log = function(m) logs[#logs + 1] = m end,
    })
    assert(#logs == 0, logs[1])
    assert(ids(out) == 'farm,garrison_tower,hut,inn,wayside_hut', ids(out))
    local by_id = {}
    for _, e in ipairs(out) do by_id[e.id] = e end
    local inn, hut, tower = by_id.inn, by_id.wayside_hut, by_id.garrison_tower
    assert(inn.class == 'tavern' and inn.weight == 2 and inn.size.x == 11 and inn.size.y == 9 and inn.size.z == 18)
    assert(inn.entrance_kind == 'door' and inn.entrance.x == 2 and inn.entrance.y == 2 and inn.entrance.z == 2)
    assert(#inn.resident_beds == 1 and inn.resident_beds[1].x == 6 and inn.resident_beds[1].y == 4 and inn.resident_beds[1].z == 13)
    assert(hut.class == 'hut' and hut.weight == 3 and #hut.resident_beds == 0)
    assert(tower.class == 'garrison' and tower.weight == 1 and tower.size.x == 8 and tower.size.y == 9 and tower.size.z == 8)
    assert(tower.entrance.x == 2 and tower.entrance.y == 1 and tower.entrance.z == 0)
    assert(#tower.resident_beds == 3)
    for _, e in ipairs(out) do assert((e.ground_offset or 0) == 0, e.id) end
end)

-- #214: resident_beds is optional; when present it must be an array of {x, y, z}.
test('resident_beds: absent, empty and a list of offsets are kept', function()
    local out = catalog.load({
        absent = entry('absent'),
        none = entry('none', {resident_beds = {}}),
        some = entry('some', {resident_beds = {{x = 1, y = 0, z = 2}, {x = 3, y = 0, z = 2}}}),
    }, {exists = function() return true end})
    assert(ids(out) == 'absent,none,some', ids(out))
    assert(out[1].resident_beds == nil and #out[2].resident_beds == 0 and #out[3].resident_beds == 2)
end)

test('resident_beds with a bad shape drops the entry', function()
    local logs = {}
    local out = catalog.load({
        notatable = entry('notatable', {resident_beds = 3}),
        badelem = entry('badelem', {resident_beds = {{x = 1, y = 0}}}),
        strelem = entry('strelem', {resident_beds = {'1,0,2'}}),
        ok = entry('ok'),
    }, {exists = function() return true end, log = function(m) logs[#logs + 1] = m end})
    assert(ids(out) == 'ok', ids(out))
    assert(#logs == 3 and logs[1]:find('bad resident_beds', 1, true), tostring(logs[1]))
end)

print('ok - roadside catalog (' .. count .. ' tests)')
