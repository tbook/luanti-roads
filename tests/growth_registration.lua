local fixture = dofile('tests/growth_fixture.lua')
local registration = dofile('src/growth_registration.lua')
local h = fixture.harness()
local now = 0
local function make(enabled)
    return registration.new({enabled = enabled, now = function() return now end, store = h.growth_store,
        adopt = function(id, actor) return h.growth:adopt(id, actor) end})
end
local status = h.seeded_road()
local writes = h.writes
local off = make(false)
off:step()
assert(off:status(status.op_id, status).state == 'disabled' and #h.growth_store:road_ids() == 0)
local reg = make(true)
assert(reg:status(status.op_id, status).state == 'pending')
reg:step()
assert(reg:status(status.op_id, status).state == 'registered')
assert(h.writes == writes and #h.growth_store:road_ids() == 1 and h.growth_store:counts().segments == 1)
now = 2; reg:step(); make(true):step()
assert(h.writes == writes and #h.growth_store:road_ids() == 1 and h.growth_store:counts().segments == 1)

-- Real stores and services recreated over durable state backfill without replay.
h = fixture.harness(); now = 0
status = h.seeded_road({requester = 'country_roads:auto'}); writes = h.writes
h.restart()
reg = make(true); reg:step()
assert(reg:status(status.op_id, h.outward:operation(status.op_id)).state == 'registered')
assert(h.writes == writes and #h.growth_store:road_ids() == 1 and h.growth_store:counts().segments == 1)
h.restart(); now = 2; reg = make(true); reg:step()
assert(#h.growth_store:road_ids() == 1 and h.growth_store:counts().segments == 1 and h.writes == writes)

-- The automatic Towns worker starts the real outward service, which then
-- produces a verified seed for the same registration path.
do
    local auto = dofile('src/outward_auto.lua')
    local fx = dofile('tests/outward_fixture.lua')
    h = fixture.harness(); now = 0
    local head = 0
    local town = {id = fixture.SID, center = {x = 0, z = 0}, completion_seq = 1, exits = {{id = fixture.EAST}}}
    local towns = {completion_head = function() return head end,
        scan = function() return head == 0 and {} or {town}, {truncation = 'none', returned = head} end,
        settlement = function() return town end, exit = function() return {source = 'street', direction = {x = 1, z = 0},
            anchor = {x = 0, z = 0}} end}
    local worker = assert(auto.new({enabled = true, now = function() return now end, time = function() return now end,
        storage = h.storage, serialize = fx.serialize, deserialize = fx.deserialize,
        connected = function() return {'walker'} end, sample = function() return {x = 0, z = 0} end,
        towns = towns, cardinal = dofile('src/outward_cardinal.lua'), policy = {select = function() return {settlement_id = fixture.SID, exit_id = fixture.EAST,
            policy = {version = 1, seed = 1}, candidates = {{x = 48, z = 0}}} end},
        service = h.outward, slot_busy = function() return h.jobs.active ~= nil end, seed = function() return '1' end}))
    head = 1
    for i = 1, 100 do now = i; worker:step(); if h.outward:status() then break end end
    assert(h.outward:status(), 'automatic worker did not start outward construction')
    h.run_until(function() return h.outward:status() == nil end)
    local built = assert(h.outward:status(fixture.SID))
    assert(built.state == 'built' and built.requester == 'country_roads:auto')
    writes = h.writes; reg = make(true); reg:step()
    assert(reg:status(built.op_id, built).state == 'registered' and h.writes == writes)
end

-- An interrupted build leaves a reservation, never an adoptable road.
h = fixture.harness(); now = 0
h.build_script = function() return {cancel = function() end} end
assert(h.outward:start({settlement_id = fixture.SID, exit_id = fixture.EAST, requester = 'country_roads:auto',
    policy = {version = 1, seed = 1}, candidates = {{x = 48, z = 0}}}))
h.run_until(function() return h.builds == 1 end)
local interrupted_id = h.outward:status().op_id
h.restart(); reg = make(true); reg:step()
local interrupted = h.outward:operation(interrupted_id)
assert(interrupted.state == 'interrupted' and reg:status(interrupted_id, interrupted).state == 'blocked')
assert(#h.growth_store:road_ids() == 0 and h.growth_store:entry(interrupted.growth.seed_id).state == 'intended')

-- Partial construction likewise remains reserved and unregistered.
h = fixture.harness(); now = 0
h.build_script = function(plan, done)
    h.after(0, function() done({code = 'partial_build', reason = 'scripted'}, {writes = 3}) end)
    return {cancel = function() end}
end
status = assert(h.build_outward({requester = 'country_roads:auto'}))
reg = make(true); reg:step()
assert(status.state == 'partial' and reg:status(status.op_id, status).state == 'blocked')
assert(#h.growth_store:road_ids() == 0)

-- A stale seam is retried, but cannot be adopted until the exact seam returns.
h = fixture.harness(); now = 0
status = h.seeded_road()
local op = h.outward:operation(status.op_id)
local seed = assert(h.growth_store:load_record(op.growth.seed_id))
local p = seed.next_seam.preserved[1]
h.set(p.x, p.y, p.z, {name = 'air', param2 = 0})
reg = make(true); reg:step()
assert(reg:status(status.op_id, status).state == 'blocked' and #h.growth_store:road_ids() == 0)
h.set(p.x, p.y, p.z, {name = p.name, param2 = p.param2})
now = 2; reg:step()
assert(reg:status(status.op_id, status).state == 'registered')

-- A transient registry write failure is visible and retried without world writes.
h = fixture.harness(); now = 0
status = h.seeded_road(); writes = h.writes
h.storage.fail_set = function(k) return k:find('growth/v1/registry', 1, true) ~= nil end
reg = make(true); reg:step()
assert(reg:status(status.op_id, status).state == 'blocked' and #h.growth_store:road_ids() == 0)
h.storage.fail_set = nil; now = 2; reg:step()
assert(reg:status(status.op_id, status).state == 'registered' and h.writes == writes)

-- A verified index entry alone cannot authorize adoption when the operation disagrees.
h = fixture.harness(); now = 0
status = h.seeded_road()
reg = registration.new({enabled = true, now = function() return now end, store = h.growth_store,
    adopt = function() return nil, {code = 'seed_unverified', reason = 'operation not verified'} end})
reg:step()
assert(reg:status(status.op_id, status).state == 'blocked' and #h.growth_store:road_ids() == 0)
print('ok - growth registration')
