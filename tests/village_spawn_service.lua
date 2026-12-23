-- SPDX-License-Identifier: GPL-3.0-or-later
-- Village spawn service (#227) over injected fakes: queue, slot, emerge, Towns wait,
-- gate, planning, road filter, building and publication.
local sites = dofile('src/village_spawn_sites.lua')
local store_mod = dofile('src/village_spawn_store.lua')
local service_mod = dofile('src/village_spawn_service.lua')
local jobs_mod = dofile('src/jobs.lua')
local fx = dofile('tests/outward_fixture.lua')
local count = 0
local function test(name, f)
    local ok, err = pcall(f)
    if not ok then error('village spawn service ' .. name .. ': ' .. tostring(err)) end
    count = count + 1
end

local SCHEMATICS = {{name = 'belltower', hwidth = 6, hdepth = 6}, {name = 'hut', hwidth = 10, hdepth = 4}}
local function world(opts)
    opts = opts or {}
    local w = {now = 0, timers = {}, calls = {}, logs = {}, data = opts.data or {}, columns = opts.columns or {}, villages = {}}
    local function call(name) w.calls[#w.calls + 1] = name end
    w.jobs = jobs_mod.new()
    w.store = store_mod.new({storage = {get = function(k) return w.data[k] end, set = function(k, v) w.data[k] = v end},
        serialize = fx.serialize, deserialize = fx.deserialize, now = function() return w.now end})
    -- Plans: by default every candidate yields a belltower at the centre and a hut 20 east of it.
    w.plan_for = opts.plan_for or function(maxp, minp)
        local cx, cz = (maxp.x + minp.x) / 2, (maxp.z + minp.z) / 2
        return {{name = 'belltower', pos = {x = cx, y = 7, z = cz}, rotat = '0'}, {name = 'hut', pos = {x = cx + 20, y = 7, z = cz}, rotat = '0'}}
    end
    w.planned = {}
    local ops = {store = w.store, sites = sites, jobs = w.jobs,
        terrain = {volume = function(plan) call('volume'); return {minp = {x = plan[1].pos.x - 50, y = 0, z = plan[1].pos.z - 50},
                maxp = {x = plan[1].pos.x + 50, y = 20, z = plan[1].pos.z + 50}} end,
            terraform = function(plan, pr, o) call('terraform'); w.protected = o.protected; w.kept = #plan; if opts.terraform_fails then return false, 'unloaded blocks' end; return true, {} end},
        settlements = {schematic_table = SCHEMATICS,
            create_site_plan = function(maxp, minp, pr)
                call('plan'); w.planned[#w.planned + 1] = {maxp = maxp, minp = minp}
                assert(maxp.x > minp.x, 'maxp first')
                return w.plan_for(maxp, minp, #w.planned)
            end,
            paths = function() call('paths') end, place_schematics = function() call('place') end},
        pseudo_random = function(seed) return {seed = seed} end,
        towns_writer = function() if w.writer_busy and (w.writer_busy == true or w.now < w.writer_busy) then return {phase = 'loading'} end end,
        road_columns = function(rect, limit)
            if opts.columns_fail then return nil, 'budget' end
            local out = {}
            for _, c in ipairs(w.columns) do
                if c.x >= rect.x1 and c.x <= rect.x2 and c.z >= rect.z1 and c.z <= rect.z2 then out[#out + 1] = c end
            end
            return out
        end,
        protected_runs = function(cols) return {runs = #cols} end,
        emerge = function(minp, maxp, done)
            call('emerge'); w.emerged = {minp, maxp}
            if not opts.emerge_hangs then done() end
        end,
        villages_nearby = function(pos, radius, limit)
            w.nearby_args = {pos, radius, limit}
            return w.villages
        end,
        after = function(delay, fn) w.timers[#w.timers + 1] = {at = w.now + delay, fn = fn, n = #w.timers} end,
        log = function(level, msg) w.logs[#w.logs + 1] = msg end,
        gate = opts.gate}
    w.svc = service_mod.new(ops)
    function w.run(seconds)
        local stop = w.now + seconds
        while true do
            local best
            for i, t in ipairs(w.timers) do if t.at <= stop and (not best or t.at < w.timers[best].at) then best = i end end
            if not best then break end
            local t = table.remove(w.timers, best)
            if t.at > w.now then w.now = t.at end
            t.fn()
        end
        w.now = stop
    end
    return w
end
local function road_end(over)
    local r = {road_id = 'road:1', revision = 3, kind = 'stopped', pos = {x = 0, y = 6, z = 0}, heading = {x = 1, z = 0}}
    for k, v in pairs(over or {}) do r[k] = v end
    return r
end
local KEY = 'road:1@3'
local function entry(w) return w.store:get(KEY) end
local function has_log(w, text)
    for _, line in ipairs(w.logs) do if line:find(text, 1, true) then return true end end
    return false
end

test('a spawn goes plan, volume, terraform, paths, place, and is published when the record shows', function()
    local w = world()
    assert(w.svc:request(road_end()))
    w.run(2)
    assert(table.concat(w.calls, ',') == 'emerge,plan,volume,emerge,terraform,paths,place', table.concat(w.calls, ','))
    local e = entry(w)
    assert(e.state == 'pending' and e.axis == 'NS' and e.kind == 'stopped')
    assert(e.tower_origin.x == 24 and e.tower_origin.z == 0 and e.centre.x == 24)
    assert(w.jobs.active == nil and w.svc:pending() == 0)
    w.villages = {{id = 'v1:24,7,0', tower_origin = {x = 24, y = 7, z = 0}}}
    w.run(10)
    e = entry(w)
    assert(e.state == 'published' and e.village_id == 'v1:24,7,0')
    assert(w.nearby_args[2] == 16 and w.nearby_args[3] == 5)
    assert(w.store:axis_override({tower_origin = {x = 24, y = 7, z = 0}}) == 'NS')
end)

test('maxp comes first and boxes follow the note', function()
    local w = world()
    w.svc:request(road_end()); w.run(2)
    local p = w.planned[1]
    assert(p.maxp.x == 64 and p.minp.x == -16 and p.maxp.y == 46)
end)

test('a record that appears late is found at the later polls; none leaves it pending', function()
    local w = world()
    w.svc:request(road_end()); w.run(2)
    w.run(20)
    assert(entry(w).state == 'pending')
    w.villages = {{id = 'v1:24,7,0', tower_origin = {x = 24, y = 7, z = 0}}}
    w.run(15)
    assert(entry(w).state == 'published')
    local w2 = world()
    w2.svc:request(road_end()); w2.run(300)
    assert(entry(w2).state == 'pending' and has_log(w2, 'still pending'))
end)

test('a restart resumes polling for pending attempts', function()
    local w = world()
    w.svc:request(road_end()); w.run(2)
    local again = world({data = w.data})
    assert(again.store:get(KEY).state == 'pending')
    again.villages = {{id = 'v1:24,7,0', tower_origin = {x = 24, y = 7, z = 0}}}
    again.svc:resume()
    again.run(10)
    assert(again.store:get(KEY).state == 'published')
end)

test('no site: every candidate is tried, then the attempt fails and is not retried', function()
    local w = world({plan_for = function() return false end})
    w.svc:request(road_end()); w.run(5)
    assert(#w.planned == 3)
    local e = entry(w)
    assert(e.state == 'failed' and e.code == 'no_site')
    assert(not table.concat(w.calls, ','):find('terraform'))
    local r, why = w.svc:request(road_end())
    assert(r == nil and why.code == 'exists')
end)

test('a dock end tries only two candidates', function()
    local w = world({plan_for = function() return nil end})
    w.svc:request(road_end({kind = 'terminal'})); w.run(5)
    assert(#w.planned == 2 and entry(w).code == 'no_site')
end)

test('the first candidate failing leaves the second to win', function()
    local w = world({plan_for = function(maxp, minp, n)
        if n == 1 then return false end
        return {{name = 'belltower', pos = {x = 5, y = 7, z = 5}, rotat = '0'}}
    end})
    w.svc:request(road_end()); w.run(5)
    assert(#w.planned == 2 and entry(w).state == 'pending')
end)

test('a plan error counts as no site for that candidate', function()
    local w = world({plan_for = function() error('boom') end})
    w.svc:request(road_end()); w.run(5)
    assert(entry(w).code == 'no_site' and w.jobs.active == nil)
end)

test('the filter drops a hut near the road and passes the road on as protected runs', function()
    -- The hut covers x 44..53, z 0..3; a road column at x 56 is within 3.
    local w = world({columns = {{x = 56, y = 6, z = 1}}})
    w.svc:request(road_end()); w.run(5)
    assert(entry(w).state == 'pending' and w.kept == 1 and w.protected.runs == 1)
    local far = world({columns = {{x = 58, y = 6, z = 1}}})
    far.svc:request(road_end()); far.run(5)
    assert(far.kept == 2)
end)

test('the belltower near a road column makes the candidate fail', function()
    local w = world({plan_for = function(maxp, minp)
        return {{name = 'belltower', pos = {x = 20, y = 7, z = 0}, rotat = '0'}}
    end, columns = {{x = 18, y = 6, z = 0}}})
    w.svc:request(road_end()); w.run(5)
    assert(entry(w).code == 'no_site' and has_log(w, 'failed: no_site'))
    assert(not table.concat(w.calls, ','):find('terraform'))
end)

test('an unreadable road fails the attempt', function()
    local w = world({columns_fail = true})
    w.svc:request(road_end()); w.run(5)
    assert(entry(w).code == 'road_unreadable' and #w.planned == 0)
end)

test('Towns busy: waits, then proceeds once idle; fails after 180 s', function()
    local w = world()
    w.writer_busy = 30
    w.svc:request(road_end()); w.run(20)
    assert(#w.planned == 0 and entry(w).state == 'planning' and w.jobs.active)
    w.run(20)
    assert(#w.planned == 1 and entry(w).state == 'pending')
    local b = world()
    b.writer_busy = true
    b.svc:request(road_end()); b.run(400)
    assert(entry(b).code == 'towns_busy' and b.jobs.active == nil and #b.planned == 0)
end)

test('an emerge that never finishes times out', function()
    local w = world({emerge_hangs = true})
    w.svc:request(road_end()); w.run(60)
    assert(entry(w).state == 'planning' and w.jobs.active)
    w.run(100)
    assert(entry(w).code == 'emerge_timeout' and w.jobs.active == nil)
end)

test('the gate runs inside the job before planning and can refuse', function()
    local seen
    local w = world({gate = function(r) seen = r; return false, 'too close to a town' end})
    w.svc:request(road_end()); w.run(5)
    assert(seen and seen.road_id == 'road:1' and #w.planned == 0)
    local e = entry(w)
    assert(e.code == 'gate' and e.reason == 'too close to a town' and w.jobs.active == nil)
    local ok = world({gate = function() return true end})
    ok.svc:request(road_end()); ok.run(5)
    assert(entry(ok).state == 'pending')
    local bad = world({gate = function() error('boom') end})
    bad.svc:request(road_end()); bad.run(5)
    assert(entry(bad).code == 'gate_error')
end)

test('a busy slot is retried, then the attempt fails', function()
    local w = world()
    local token = w.jobs:hold({kind = 'growth', cancel = function() end, status = function() return {} end})
    w.svc:request(road_end()); w.run(30)
    assert(#w.planned == 0 and entry(w).state == 'planning')
    w.jobs:release(token)
    w.run(10)
    assert(entry(w).state == 'pending')
    local b = world()
    b.jobs:hold({kind = 'growth', cancel = function() end, status = function() return {} end})
    b.svc:request(road_end()); b.run(300)
    assert(entry(b).code == 'slot_busy')
end)

test('terraform failure after the building record is saved is a failed attempt', function()
    local w = world({terraform_fails = true})
    w.svc:request(road_end()); w.run(5)
    local e = entry(w)
    assert(e.state == 'failed' and e.code == 'terraform_failed' and e.tower_origin and e.reason == 'unloaded blocks', tostring(e.reason))
    assert(w.jobs.active == nil and not table.concat(w.calls, ','):find('place'))
end)

test('the attempt is saved as planning before any world work', function()
    local w = world({emerge_hangs = true})
    w.svc:request(road_end())
    assert(entry(w) == nil)
    w.run(2)
    local e = entry(w)
    assert(e.state == 'planning' and table.concat(w.calls, ',') == 'emerge')
    assert(e.centre.x == 24 and e.axis == 'NS')
end)

test('a request is rejected when invalid, duplicate, or the queue is full', function()
    local w = world()
    local r, e = w.svc:request({road_id = 'x'})
    assert(r == nil and e.code == 'invalid_request')
    r, e = w.svc:request(road_end({heading = {x = 0, z = 0}}))
    assert(r == nil and e.code == 'invalid_request')
    assert(w.svc:request(road_end()))
    r, e = w.svc:request(road_end())
    assert(r == nil and e.code == 'exists')
    for i = 1, 7 do assert(w.svc:request(road_end({road_id = 'r' .. i}))) end
    r, e = w.svc:request(road_end({road_id = 'overflow'}))
    assert(r == nil and e.code == 'queue_full')
end)

test('an unreadable store disables requests', function()
    local w = world()
    w.data['village_spawn/v1'] = 'junk('
    local s = store_mod.new({storage = {get = function(k) return w.data[k] end, set = function() end},
        serialize = fx.serialize, deserialize = fx.deserialize, now = os.time})
    local svc = service_mod.new({store = s, sites = sites, after = function() end, log = function() end})
    local r, e = svc:request(road_end())
    assert(r == nil and e.code == 'disabled')
end)

test('two requests run one after the other', function()
    local w = world()
    assert(w.svc:request(road_end({road_id = 'a'})) and w.svc:request(road_end({road_id = 'b'})))
    w.run(20)
    assert(w.store:get('a@3').state == 'pending' and w.store:get('b@3').state == 'pending')
end)
print('village_spawn_service: ' .. count .. ' tests passed')
