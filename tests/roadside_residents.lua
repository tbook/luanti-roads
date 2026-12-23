-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside residents (#199, #214): one mobs_mc:villager per free bed, over fake engine calls.
local residents = dofile('src/roadside_residents.lua')
local count = 0
local function test(name, f)
    local ok, err = pcall(f)
    if not ok then error('roadside residents ' .. name .. ': ' .. tostring(err)) end
    count = count + 1
end

-- Fake engine: metas keyed by position, entities recorded per spawn.
local function engine(opts)
    opts = opts or {}
    local e = {metas = {}, spawned = {}, next_id = 0}
    e.registered_entities = opts.absent and {} or {['mobs_mc:villager'] = {}}
    function e.get_meta(pos)
        local key = pos.x .. ',' .. pos.y .. ',' .. pos.z
        e.metas[key] = e.metas[key] or {}
        local store = e.metas[key]
        return {get_string = function(_, k) return store[k] or '' end, set_string = function(_, k, v) store[k] = v end}
    end
    function e.add_entity(pos, name)
        if opts.spawn_error then error('add_entity boom') end
        if opts.spawn_nil then return nil end
        e.next_id = e.next_id + 1
        e.spawned[#e.spawned + 1] = {pos = pos, name = name}
        local ent = {_id = 'v' .. e.next_id}
        return {get_luaentity = function() return ent end}
    end
    return e
end

local BEDS = {{x = 1, y = 1, z = 1}, {x = 2, y = 1, z = 1}}

test('one villager per free bed, with _bed and the bed meta set', function()
    local e = engine()
    assert(residents.spawn(BEDS, e) == 2)
    assert(#e.spawned == 2 and e.spawned[1].name == 'mobs_mc:villager')
    local meta = e.get_meta({x = 1, y = 1, z = 1})
    assert(meta:get_string('villager') == 'v1', meta:get_string('villager'))
    assert(e.get_meta({x = 2, y = 1, z = 1}):get_string('villager') == 'v2')
end)

test('the meta guard prevents duplicate spawns on a second call', function()
    local e = engine()
    assert(residents.spawn(BEDS, e) == 2)
    assert(residents.spawn(BEDS, e) == 0)
    assert(#e.spawned == 2, #e.spawned)
end)

test('no beds means no villagers', function()
    local e = engine()
    assert(residents.spawn({}, e) == 0 and #e.spawned == 0)
    assert(residents.spawn(nil, e) == 0 and #e.spawned == 0)
end)

test('a missing mobs_mc means nothing spawns', function()
    local e = engine({absent = true})
    assert(residents.spawn(BEDS, e) == 0 and #e.spawned == 0)
end)

test('a nil entity from add_entity skips that bed without claiming it', function()
    local e = engine({spawn_nil = true})
    assert(residents.spawn(BEDS, e) == 0)
    assert(e.get_meta(BEDS[1]):get_string('villager') == '')
end)

test('a spawn error propagates to the caller', function()
    local e = engine({spawn_error = true})
    assert(not pcall(residents.spawn, BEDS, e))
end)

-- #214: staffed beds. nil keeps every free bed staffed; a list staffs only those beds
-- and reserves the rest with country_roads:guest.
local THREE = {{x = 1, y = 1, z = 1}, {x = 2, y = 1, z = 1}, {x = 3, y = 1, z = 1}}

test('staffed nil keeps today behaviour: every free bed gets a villager, no guests', function()
    local e = engine()
    assert(residents.spawn(THREE, e, nil) == 3)
    for _, b in ipairs(THREE) do assert(e.get_meta(b):get_string('villager') ~= residents.GUEST) end
end)

test('staffed empty list spawns nothing and reserves every bed', function()
    local e = engine()
    assert(residents.spawn(THREE, e, {}) == 0 and #e.spawned == 0)
    for _, b in ipairs(THREE) do assert(e.get_meta(b):get_string('villager') == 'country_roads:guest') end
end)

test('a staffed list spawns only on the listed beds and reserves the spare ones', function()
    local e = engine()
    assert(residents.spawn(THREE, e, {{x = 1, y = 1, z = 1}, {x = 3, y = 1, z = 1}}) == 2)
    assert(#e.spawned == 2 and e.spawned[1].pos.x == 1 and e.spawned[2].pos.x == 3)
    assert(e.get_meta(THREE[1]):get_string('villager') == 'v1')
    assert(e.get_meta(THREE[2]):get_string('villager') == 'country_roads:guest')
    assert(e.get_meta(THREE[3]):get_string('villager') == 'v2')
end)

test('a staffed position that is not a placed bed is ignored', function()
    local e = engine()
    assert(residents.spawn(THREE, e, {{x = 9, y = 9, z = 9}}) == 0)
    for _, b in ipairs(THREE) do assert(e.get_meta(b):get_string('villager') == 'country_roads:guest') end
end)

test('a bed that already has a villager is left alone', function()
    local e = engine()
    e.get_meta(THREE[2]):set_string('villager', 'old')
    assert(residents.spawn(THREE, e, {}) == 0)
    assert(e.get_meta(THREE[2]):get_string('villager') == 'old')
end)

test('reservation happens even without mobs_mc, and nothing spawns', function()
    local e = engine({absent = true})
    assert(residents.spawn(THREE, e, {{x = 1, y = 1, z = 1}}) == 0 and #e.spawned == 0)
    assert(e.get_meta(THREE[1]):get_string('villager') == '')
    assert(e.get_meta(THREE[2]):get_string('villager') == 'country_roads:guest')
end)

print('ok - ' .. count .. ' roadside residents tests')
