-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside site store: states, restart conversion, cap, storage failures and cell queries.
local roadside_store = dofile('src/roadside_store.lua')
local fx = dofile('tests/outward_fixture.lua')
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('roadside store '..name..': '..tostring(err)) end
    count = count + 1
end
local L = roadside_store.LIMITS

local function new_store(storage)
    storage = storage or fx.storage()
    return roadside_store.new({storage = storage, serialize = fx.serialize, deserialize = fx.deserialize}), storage
end
local function site(id, x, z)
    return {id = id, pos = {x = x, y = 64, z = z}, rect = {x1 = -4, z1 = -3, x2 = 4, z2 = 3},
        rotation = 90, asset = 'house_a', segment_id = id..':seg', road_id = 'road-1'}
end

test('begin persists building, mark_placed records residents', function()
    local store, storage = new_store()
    local rec = assert(store:begin(site('a', 10, 20)))
    assert(rec.state == 'building')
    assert(storage.data[roadside_store.KEY], 'written before returning')
    local placed = assert(store:mark_placed('a', {residents = 2}))
    assert(placed.state == 'placed' and placed.residents == 2)
    assert(store:site('a').state == 'placed')
    local again = new_store(storage)
    assert(again:site('a').state == 'placed' and again:site('a').residents == 2)
end)

test('a caller cannot choose the initial state, and accessors return copies', function()
    local store = new_store()
    local s = site('a', 0, 0); s.state = 'placed'
    assert(store:begin(s).state == 'building')
    local copy = store:site('a'); copy.state = 'hacked'
    assert(store:site('a').state == 'building')
end)

test('transitions only leave building, and unknown or duplicate sites are refused', function()
    local store = new_store()
    assert(store:begin(site('a', 0, 0)))
    local ok, e = store:begin(site('a', 5, 5))
    assert(not ok and e.code == 'duplicate')
    assert(store:mark_placed('a'))
    ok, e = store:mark_placed('a')
    assert(not ok and e.code == 'invalid_state')
    ok, e = store:mark_uncertain('a')
    assert(not ok and e.code == 'invalid_state')
    ok, e = store:mark_placed('nope')
    assert(not ok and e.code == 'missing')
    ok, e = store:begin({id = 'b'})
    assert(not ok and e.code == 'invalid')
    ok, e = store:begin(site('c', 0, 0))
    assert(ok)
    ok, e = store:mark_placed('c', {pos = {x = 99, y = 0, z = 99}, residents = -1})
    assert(not ok and e.code == 'invalid')
    assert(store:site('c').pos.x == 0 and store:site('c').state == 'building')
end)

test('restart converts building to uncertain and keeps placed and uncertain sites', function()
    local store, storage = new_store()
    assert(store:begin(site('placed', 0, 0)))
    assert(store:mark_placed('placed'))
    assert(store:begin(site('unsure', 300, 0)))
    assert(store:begin(site('pending', 600, 0)))
    assert(store:mark_uncertain('pending'))
    assert(store:begin(site('building', 900, 0)))
    local again = new_store(storage)
    assert(again:count() == 4)
    assert(again:site('placed').state == 'placed')
    assert(again:site('unsure').state == 'uncertain' and again:site('building').state == 'uncertain')
    assert(again:site('pending').state == 'uncertain')
    -- Conversion was persisted, so a further restart changes nothing new.
    local third = new_store(storage)
    assert(third:site('building').state == 'uncertain')
    -- Uncertain sites never return to building and still count for spacing.
    local ok, e = again:mark_placed('unsure')
    assert(not ok and e.code == 'invalid_state')
    local near = again:nearest_within({x = 290, z = 0}, 15)
    assert(near.id == 'unsure')
end)

test('a failed save refuses the new site and leaves the store unchanged', function()
    local store, storage = new_store()
    assert(store:begin(site('a', 0, 0)))
    storage.fail_set = true
    local ok, e = store:begin(site('b', 300, 0))
    assert(not ok and e.code == 'storage_failed')
    assert(store:site('b') == nil and store:count() == 1)
    assert(store:nearest_within({x = 300, z = 0}, 10) == nil)
    ok, e = store:mark_placed('a')
    assert(not ok and e.code == 'storage_failed')
    assert(store:site('a').state == 'building')
    storage.fail_set = nil
    assert(store:begin(site('b', 300, 0)))
    assert(store:count() == 2)
end)

test('unreadable or malformed storage blocks writes and spacing queries', function()
    local storage = fx.storage({[roadside_store.KEY] = 'not a table'})
    local store = new_store(storage)
    local ok, e = store:begin(site('a', 0, 0))
    assert(not ok and e.code == 'unreadable')
    assert(store:nearest_within({x = 0, z = 0}, 10) == nil)
    local _, why = store:nearest_within({x = 0, z = 0}, 10)
    assert(why and why.code == 'unreadable')
    assert(storage.data[roadside_store.KEY] == 'not a table', 'unreadable data is not overwritten')

    local broken = fx.storage()
    broken.fail_get = true
    store = new_store(broken)
    ok, e = store:begin(site('a', 0, 0))
    assert(not ok and e.code == 'unreadable')
end)

test('the cap refuses a new site, and an oversize stored document is unreadable', function()
    local sites = {}
    for i = 1, L.sites do
        local s = site('s'..i, (i % 100) * 300, math.floor(i / 100) * 300)
        s.state = 'placed'
        sites['s'..i] = s
    end
    local storage = fx.storage({[roadside_store.KEY] = fx.serialize({schema = 1, sites = sites})})
    local store = new_store(storage)
    assert(store:count() == L.sites)
    local ok, e = store:begin(site('extra', 5000, 5000))
    assert(not ok and e.code == 'cap' and e.limit == L.sites)
    assert(store:count() == L.sites)
    -- Replacing a stored site is not a new site, so it is still refused as a duplicate, not a cap.
    ok, e = store:begin(site('s1', 0, 0))
    assert(not ok and e.code == 'duplicate')

    sites.extra = site('extra', 5000, 5000); sites.extra.state = 'placed'
    storage = fx.storage({[roadside_store.KEY] = fx.serialize({schema = 1, sites = sites})})
    store = new_store(storage)
    assert(store:count() == nil and select(2, store:count()).code == 'unreadable')
end)

test('nearest_within uses inclusive straight-line distance across cell boundaries', function()
    local store = new_store()
    assert(store:begin(site('origin', 255, 0)))
    assert(store:begin(site('across', 256, 256)))
    assert(store:begin(site('negative', -1, -1)))
    assert(store:begin(site('far_negative', -257, -1)))
    assert(store:begin(site('north', 0, -300)))

    local found, d = store:nearest_within({x = 250, z = 0}, 10)
    assert(found.id == 'origin' and d == 5)
    found, d = store:nearest_within({x = 255, z = 255}, 2)
    assert(found.id == 'across' and math.abs(d - math.sqrt(2)) < 1e-9)
    -- Corner of cell 0:0 reaches into cell -1:-1 at distance sqrt(8).
    found, d = store:nearest_within({x = 1, z = 1}, 3)
    assert(found.id == 'negative' and math.abs(d - math.sqrt(8)) < 1e-9)
    found = store:nearest_within({x = 1, z = 1}, 2.5)
    assert(found == nil)
    -- Exactly at the radius counts.
    local exact = new_store()
    assert(exact:begin(site('edge', 3, 4)))
    found, d = exact:nearest_within({x = 0, z = 0}, 5)
    assert(found.id == 'edge' and d == 5)
    assert(exact:nearest_within({x = 0, z = 0}, 4.99) == nil)
    -- Negative coordinates: site in cell -2:-1 queried from cell -1:0.
    found = store:nearest_within({x = -256, z = 0}, 2)
    assert(found.id == 'far_negative')
    -- Far away is not found, and the vertical component is ignored.
    assert(store:nearest_within({x = 1000, z = 1000}, 100) == nil)
    local above = new_store()
    local high = site('high', 0, 0); high.pos.y = 900
    assert(above:begin(high))
    found, d = above:nearest_within({x = 0, z = 0}, 1)
    assert(found.id == 'high' and d == 0)
    -- The nearest site wins over farther ones inside the radius.
    found = store:nearest_within({x = 0, z = -1}, 300)
    assert(found.id == 'negative')
end)

test('nearest_within rejects an oversize radius and bad positions', function()
    local store = new_store()
    local ok, e = store:nearest_within({x = 0, z = 0}, L.query_radius + 1)
    assert(ok == nil and e.code == 'invalid_request')
    ok, e = store:nearest_within({x = 0.5, z = 0}, 10)
    assert(ok == nil and e.code == 'invalid_request')
    ok, e = store:nearest_within({x = 0, z = 0}, -1)
    assert(ok == nil and e.code == 'invalid_request')
end)

print('ok - '..count..' roadside store tests')
