-- SPDX-License-Identifier: GPL-3.0-or-later
-- Durable village spawn record (#227): states, save rules, restart, unreadable.
local store_mod = dofile('src/village_spawn_store.lua')
local fx = dofile('tests/outward_fixture.lua')
local count = 0
local function test(name, f)
    local ok, err = pcall(f)
    if not ok then error('village spawn store ' .. name .. ': ' .. tostring(err)) end
    count = count + 1
end
local function world()
    local data = {}
    return {data = data, storage = {get = function(k) return data[k] end, set = function(k, v) data[k] = v end}}
end
local function open(w, extra)
    local ops = {storage = w.storage, serialize = fx.serialize, deserialize = fx.deserialize, now = function() return 1000 end,
        log = function() end}
    for k, v in pairs(extra or {}) do ops[k] = v end
    return store_mod.new(ops)
end
local function fields(over)
    local f = {kind = 'stopped', road_end = {x = 10, y = 5, z = 7}, heading = {x = 1, z = 0}, axis = 'NS', centre = {x = 34, y = 5, z = 7}}
    for k, v in pairs(over or {}) do f[k] = v end
    return f
end
local function doc(w) return fx.deserialize(w.data['village_spawn/v1']) end
local TOWER = {x = 40, y = 6, z = 9}

test('begin saves a planning attempt before returning, and a key is never begun twice', function()
    local w = world(); local s = open(w)
    assert(s:begin('r@1', fields()))
    assert(doc(w).ends['r@1'].state == 'planning')
    local again, e = s:begin('r@1', fields())
    assert(again == nil and e.code == 'exists')
    assert(s:count() == 1)
end)

test('states move forward only', function()
    local w = world(); local s = open(w)
    s:begin('r@1', fields())
    local r, e = s:update('r@1', 'pending')
    assert(r == nil and e.code == 'invalid_transition')
    r, e = s:update('r@1', 'building')           -- needs a tower origin
    assert(r == nil and e.code == 'invalid_request' and s:get('r@1').state == 'planning')
    assert(s:update('r@1', 'building', {tower_origin = TOWER, centre = TOWER}))
    assert(s:update('r@1', 'pending'))
    assert(s:update('r@1', 'published', {village_id = 'v1:40,6,9'}))
    assert(doc(w).ends['r@1'].village_id == 'v1:40,6,9')
    local x, xe = s:update('r@1', 'failed')
    assert(x == nil and xe.code == 'invalid_transition')
    s:begin('r@2', fields())
    assert(s:update('r@2', 'failed', {code = 'no_site', reason = 'x'}))
    assert(s:get('r@2').code == 'no_site')
    assert(s:update('r@2', 'building', {tower_origin = TOWER}) == nil)
end)

test('a failed save rolls back and reports', function()
    local w = world()
    local fail = false
    local s = open(w, {storage = {get = function(k) return w.data[k] end, set = function(k, v) if not fail then w.data[k] = v end end}})
    fail = true
    local r, e = s:begin('r@1', fields())
    assert(r == nil and e.code == 'storage_failed' and s:count() == 0)
    fail = false
    assert(s:begin('r@1', fields()))
    fail = true
    r, e = s:update('r@1', 'failed', {code = 'x'})
    assert(r == nil and e.code == 'storage_failed' and s:get('r@1').state == 'planning')
end)

test('restart: planning becomes failed (interrupted), building becomes pending', function()
    local w = world(); local s = open(w)
    s:begin('a@1', fields()); s:begin('b@1', fields()); s:begin('c@1', fields())
    s:update('b@1', 'building', {tower_origin = TOWER})
    s:update('c@1', 'building', {tower_origin = TOWER}); s:update('c@1', 'pending')
    local t = open(w)
    assert(t:get('a@1').state == 'failed' and t:get('a@1').code == 'interrupted')
    assert(t:get('b@1').state == 'pending' and t:get('c@1').state == 'pending')
    assert(doc(w).ends['a@1'].state == 'failed')       -- the conversion was saved
    assert(t:begin('a@1', fields()) == nil)             -- and the key is still taken
end)

test('the record is capped', function()
    local w = world(); local s = open(w)
    for i = 1, store_mod.MAX_ENDS do assert(s:begin('r@' .. i, fields())) end
    local r, e = s:begin('extra@1', fields())
    assert(r == nil and e.code == 'full')
end)

test('an unreadable document disables the store and is never overwritten', function()
    for _, text in ipairs({'garbage(', fx.serialize({schema = 2, ends = {}}),
        fx.serialize({schema = 1, ends = {x = {state = 'bogus'}}})}) do
        local w = world(); w.data['village_spawn/v1'] = text
        local s = open(w)
        assert(s:unreadable())
        local r, e = s:begin('r@1', fields())
        assert(r == nil and e.code == 'unreadable')
        assert(w.data['village_spawn/v1'] == text)
    end
    local s = store_mod.new({storage = {get = function() error('no') end, set = function() end}, serialize = fx.serialize,
        deserialize = fx.deserialize, now = os.time})
    assert(s:unreadable())
end)

test('axis_override matches the tower origin of building, pending and published attempts', function()
    local w = world(); local s = open(w)
    s:begin('a@1', fields({axis = 'EW'}))
    assert(s:axis_override({tower_origin = TOWER}) == nil)       -- planning: no origin yet
    s:update('a@1', 'building', {tower_origin = TOWER})
    assert(s:axis_override({tower_origin = {x = 40, y = 6, z = 9}}) == 'EW')
    s:update('a@1', 'pending')
    assert(s:axis_override({tower_origin = TOWER}) == 'EW')
    s:update('a@1', 'published', {village_id = 'v1:40,6,9'})
    assert(s:axis_override({tower_origin = TOWER}) == 'EW')
    assert(s:axis_override({tower_origin = {x = 41, y = 6, z = 9}}) == nil)
    assert(s:axis_override({id = 'v1:x'}) == nil and s:axis_override(nil) == nil)
end)
print('village_spawn_store: ' .. count .. ' tests passed')
