-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside service (#197): the growth hook, then the queue, stages and write step over fakes.
local sites = dofile('src/roadside_sites.lua')
local place = dofile('src/roadside_place.lua')
local store_mod = dofile('src/roadside_store.lua')
local service_mod = dofile('src/roadside_service.lua')
local jobs_mod = dofile('src/jobs.lua')
local surface = dofile('src/surface.lua')
local fx = dofile('tests/outward_fixture.lua')
local fixture = dofile('tests/growth_fixture.lua')
local count = 0
local function test(name, f)
    local ok, err = pcall(f)
    if not ok then error('roadside service ' .. name .. ': ' .. tostring(err)) end
    count = count + 1
end

------------------------------------------------------------------ growth hook
test('the hook fires once for a built leg, with the road and segment', function()
    local h = fixture.harness()
    local id = h.adopted()
    local calls = {}
    h.on_segment_built = function(r, s) calls[#calls + 1] = {r, s} end
    assert(h.run_cycle(id))
    assert(#calls == 1, #calls)
    assert(calls[1][1] == id and calls[1][2] == h.road(id).last_segment_id)
end)

test('a hook error does not change the road outcome', function()
    local plain = fixture.harness()
    local pid = plain.adopted(); assert(plain.run_cycle(pid))
    local want = plain.road(pid)
    local h = fixture.harness()
    local id = h.adopted()
    h.on_segment_built = function() error('boom') end
    assert(h.run_cycle(id))
    local got = h.road(id)
    assert(got.state == want.state and got.revision == want.revision and got.state == 'open')
    local logged = false
    for _, line in ipairs(h.logs) do if line:find('segment hook failed', 1, true) then logged = true end end
    assert(logged)
end)

test('the hook never fires for a failed cycle', function()
    local h = fixture.harness()
    local id = h.adopted()
    local calls = 0
    h.on_segment_built = function() calls = calls + 1 end
    h.on_planner = function() end
    h.column_override = function() return {status = 'water', reason = 'water'} end
    h.run_cycle(id)
    assert(h.builds == 0 and calls == 0, h.builds .. ' ' .. calls)
end)

test('the hook never fires for a port', function()
    local h = fixture.harness({dock_candidates = dofile('src/dock_candidates.lua'),
        bridge_candidates = dofile('src/bridge_candidates.lua')})
    local id = h.adopted()
    local endpoint = h.road(id).endpoint
    local WATER = {name = 'mcl_core:water_source', param2 = 0}
    for x = endpoint.x + 2, endpoint.x + 100 do for z = -40, 40 do h.set(x, 0, z, WATER) end end
    h.column_override = function(x) if x >= endpoint.x + 2 then return {status = 'water', reason = 'water'} end end
    local calls = 0
    h.on_segment_built = function() calls = calls + 1 end
    assert(h.run_cycle(id))
    assert(h.growth:status(id).result == 'port' and calls == 0, calls)
end)

------------------------------------------------------------------ service
local HUT = {id = 'hut', weight = 1, class = 'hut', path = 'p.mts', data_path = 'p.lua', size = {x = 9, y = 9, z = 8},
    entrance = {x = 4, y = 2, z = 2, facing = '-Z'}, entrance_kind = 'door'}

local function world(opts)
    opts = opts or {}
    local w = {now = 0, timers = {}, events = {}, logs = {}, nodes = {}, players = opts.players or {},
        near = false, emerges = 0}
    w.jobs = jobs_mod.new()
    w.storage = fx.storage()
    w.store = store_mod.new({storage = w.storage, serialize = fx.serialize, deserialize = fx.deserialize})
    local function ev(name) w.events[#w.events + 1] = name end
    -- Raw store so the order of begin and marks is visible.
    local real = w.store
    local proxy = setmetatable({}, {__index = function(_, k)
        local f = real[k]
        if k == 'begin' or k == 'mark_placed' or k == 'mark_uncertain' then
            return function(self, ...) ev(k); return f(real, ...) end
        end
        return function(self, ...) return f(real, ...) end
    end})
    w.proxy = proxy
    w.terrain = {
        volume = function(plan, schematics)
            local p = plan[1].pos
            return {minp = {x = p.x - 40, y = p.y - 20, z = p.z - 40}, maxp = {x = p.x + 48, y = p.y + 40, z = p.z + 48}}
        end,
        terraform = function(plan, _, options)
            ev('terraform'); w.terraformed = {plan = plan, options = options}
            if opts.terraform_false then return false, 'declined' end
            return true, {}
        end,
    }
    w.place = {rotate_offset = place.rotate_offset, place = function(entry, pos, rot)
        ev('place'); w.placed = {entry = entry, pos = pos, rot = rot}
        if opts.place_error then return nil, 'schematic placement failed' end
        return true, {box = {min = pos, max = pos}, beds = {{x = 1, y = 1, z = 1}, {x = 2, y = 1, z = 1}}}
    end}
    w.road_cols = function(rect)
        local out = {}
        for x = rect.x1, rect.x2 do if rect.z1 <= 0 and rect.z2 >= 0 then out[#out + 1] = {x = x, y = 0, z = 0, kind = 'road'} end end
        return out
    end
    w.record = {centerline = {{x = 0, y = 0, z = 0}, {x = 100, y = 0, z = 0}}}
    local function after(delay, fn) w.timers[#w.timers + 1] = {at = w.now + delay, fn = fn, n = #w.timers} end
    w.service = service_mod.new({
        catalog = opts.catalog or {HUT}, sites = sites, store = proxy, place = w.place, modpath = '.', place_engine = {}, terrain = w.terrain,
        jobs = w.jobs, load_record = function() return w.record end,
        road_columns = function(rect, limit) return w.road_cols(rect, limit) end,
        settlements_nearby = function() return w.near end,
        players = function() return w.players end,
        emerge = function(minp, maxp, done)
            w.emerges = w.emerges + 1
            if opts.emerge_hang and w.emerges >= opts.emerge_hang then return end
            done()
        end,
        get_node = function(p) if p.y <= 0 then return {name = 'mcl_core:dirt_with_grass', param2 = 0} end return {name = 'air', param2 = 0} end,
        is_protected = function() return false end, classify = surface.classify,
        after = after, log = function(level, msg) w.logs[#w.logs + 1] = msg end,
        spacing_min = opts.spacing_min, spacing_max = opts.spacing_max,
        residents = function(beds, staffed)
            w.residents_beds = beds
            w.staffed = staffed
            if opts.residents_error then error('spawn boom') end
            return opts.residents_count or #beds
        end,
    })
    function w.run()
        local guard = 0
        while #w.timers > 0 do
            guard = guard + 1; assert(guard < 500, 'timers do not settle')
            table.sort(w.timers, function(a, b) if a.at ~= b.at then return a.at < b.at end return a.n < b.n end)
            local t = table.remove(w.timers, 1)
            w.now = t.at; t.fn()
        end
    end
    function w.last_log() return w.logs[#w.logs] end
    return w
end

test('a good leg gets a building, in the order intent, terraform, place, mark', function()
    local w = world()
    assert(w.service.enqueue('r1', 'auto:1:1'))
    w.run()
    assert(table.concat(w.events, ',') == 'begin,terraform,place,mark_placed', table.concat(w.events, ','))
    local site = w.store:site('roadside:auto:1:1')
    assert(site and site.state == 'placed' and site.residents == 2 and site.asset == 'hut')
    assert(w.last_log():find('placed hut', 1, true), w.last_log())
    assert(w.terraformed.options.protected and #w.terraformed.options.protected > 0, 'road rows are protected')
    assert(w.jobs.active == nil, 'slot released')
    assert(w.placed.pos.x == site.pos.x and w.placed.pos.y == 0)
end)

test('a bridge leg is skipped without writing', function()
    local w = world()
    w.record.bridge = {kind = 'direct'}
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(#w.events == 0 and w.last_log():find('not a plain road leg', 1, true), w.last_log())
end)

test('a settlement nearby skips the leg', function()
    local w = world()
    w.near = true
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(#w.events == 0 and w.last_log():find('settlement', 1, true), w.last_log())
end)

test('a player nearby skips the leg', function()
    local w = world({players = {{x = 40, y = 0, z = 0}}})
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(#w.events == 0 and w.last_log():find('player', 1, true), w.last_log())
end)

test('a busy slot is retried every 5 s and dropped after 6 tries', function()
    local w = world()
    local token = assert(w.jobs:hold({cancel = function() end, status = function() return {} end}))
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(#w.events == 0 and w.last_log():find('slot busy', 1, true), w.last_log())
    assert(w.store:site('roadside:auto:1:1') == nil)
    w.jobs:release(token)
    local w2 = world()
    local t2 = assert(w2.jobs:hold({cancel = function() end, status = function() return {} end}))
    w2.after_release = true
    w2.service.enqueue('r1', 'auto:1:1')
    -- Free the slot after two retries: it then succeeds.
    local freed = false
    local orig = w2.timers
    for _ = 1, 200 do
        if #w2.timers == 0 then break end
        table.sort(w2.timers, function(a, b) if a.at ~= b.at then return a.at < b.at end return a.n < b.n end)
        local t = table.remove(w2.timers, 1); w2.now = t.at
        if not freed and w2.now >= 10 then w2.jobs:release(t2); freed = true end
        t.fn()
    end
    assert(w2.store:site('roadside:auto:1:1').state == 'placed')
end)

test('an emerge timeout skips in either stage', function()
    for _, hang in ipairs({1, 2}) do
        local w = world({emerge_hang = hang})
        w.service.enqueue('r1', 'auto:1:1'); w.run()
        assert(#w.events == 0 and w.last_log():find('emerge timeout', 1, true), hang .. ' ' .. w.last_log())
        assert(w.store:count() == 0)
    end
end)

test('Living Villages declining after intent leaves an uncertain site that still counts', function()
    local w = world({terraform_false = true})
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(table.concat(w.events, ',') == 'begin,terraform,mark_uncertain', table.concat(w.events, ','))
    local site = w.store:site('roadside:auto:1:1')
    assert(site.state == 'uncertain')
    assert(w.store:nearest_within({x = site.pos.x, z = site.pos.z}, 10), 'counts for spacing')
    assert(w.jobs.active == nil)
end)

test('a placement error leaves an uncertain site', function()
    local w = world({place_error = true})
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(table.concat(w.events, ',') == 'begin,terraform,place,mark_uncertain', table.concat(w.events, ','))
    assert(w.store:site('roadside:auto:1:1').state == 'uncertain' and w.jobs.active == nil)
end)

test('the queue holds 8 and drops the rest', function()
    local w = world()
    local accepted = 0
    for i = 1, 12 do if w.service.enqueue('r1', 'auto:1:' .. i) then accepted = accepted + 1 end end
    assert(accepted == 8 and w.service.pending() == 8)
    local dropped = 0
    for _, line in ipairs(w.logs) do if line:find('queue full', 1, true) then dropped = dropped + 1 end end
    assert(dropped == 4)
end)

test('a road that appears in the real volume during its emerge is protected', function()
    local w = world()
    local base = w.road_cols
    w.road_cols = function(rect, limit)
        local out = base(rect, limit)
        -- Stage 1 is emerge 1, the real volume emerge 2: the road appears after the latter starts.
        if w.emerges >= 2 and rect.z2 >= 30 and rect.z1 <= 30 then out[#out + 1] = {x = rect.x1 + 1, y = 0, z = 30, kind = 'road'} end
        return out
    end
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    local protected = w.terraformed and w.terraformed.options.protected
    assert(protected, 'placed')
    local seen = false
    for _, r in ipairs(protected) do if r.z0 == 30 then seen = true end end
    assert(seen, 'late road row is protected')
end)

test('a throwing mark still releases the slot', function()
    local w = world()
    local real = w.store.mark_placed
    w.store.mark_placed = function() error('disk') end
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(w.jobs.active == nil, 'slot released')
    assert(w.last_log():find('mark error', 1, true), w.last_log())
end)

test('the service records the spawned count, not the bed count', function()
    local w = world({residents_count = 1})
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(#w.residents_beds == 2, 'placer beds are passed on')
    local site = w.store:site('roadside:auto:1:1')
    assert(site.state == 'placed' and site.residents == 1, tostring(site.residents))
end)

test('no resident_beds field: staffed is nil', function()
    local w = world()
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    assert(w.staffed == nil and #w.residents_beds == 2)
end)

-- #214: the staffed beds are the offset rotated for the placed rotation, plus the min corner.
-- Expected offsets for {x=1,y=0,z=0} in a 9x9x8 building: 0 -> (1,0,0), 90 -> (0,0,7),
-- 180 -> (7,0,7), 270 -> (7,0,1).
test('resident_beds: staffed positions follow every placed rotation (non-square size)', function()
    local entry = {id = 'staffed', weight = 1, class = 'hut', path = 'p.mts', data_path = 'p.lua',
        size = {x = 9, y = 9, z = 8}, entrance = {x = 4, y = 2, z = 2, facing = '-Z'}, entrance_kind = 'door',
        resident_beds = {{x = 1, y = 0, z = 0}}}
    local expect = {[0] = {1, 0, 0}, [90] = {0, 0, 7}, [180] = {7, 0, 7}, [270] = {7, 0, 1}}
    local seen, checked = {}, 0
    for i = 1, 200 do
        local w = world({catalog = {entry}})
        if i % 2 == 0 then w.record.centerline = {{x = 0, y = 0, z = 0}, {x = 0, y = 0, z = 100}} end
        w.service.enqueue('r1', 'auto:1:' .. i); w.run()
        if w.placed then
            local rot, pos = tonumber(w.placed.rot), w.placed.pos
            local e = assert(expect[rot], 'rotation ' .. tostring(rot))
            assert(w.staffed and #w.staffed == 1, 'one staffed bed')
            local got = w.staffed[1]
            assert(got.x == pos.x + e[1] and got.y == pos.y + e[2] and got.z == pos.z + e[3],
                'rot ' .. rot .. ' got ' .. got.x .. ',' .. got.y .. ',' .. got.z)
            seen[rot] = true
            checked = checked + 1
        end
    end
    assert(checked > 0, 'some building placed')
    for rot in pairs(expect) do assert(seen[rot], 'rotation ' .. rot .. ' not covered') end
end)

test('a spawn error leaves the site placed with no residents', function()
    local w = world({residents_error = true})
    w.service.enqueue('r1', 'auto:1:1'); w.run()
    local site = w.store:site('roadside:auto:1:1')
    assert(site and site.state == 'placed' and site.residents == 0, tostring(site and site.state))
    assert(w.jobs.active == nil, 'slot released')
    assert(w.last_log():find('placed hut', 1, true), w.last_log())
    local logged = false
    for _, line in ipairs(w.logs) do if line:find('residents failed', 1, true) then logged = true end end
    assert(logged)
end)

print('ok - ' .. count .. ' roadside service tests')
