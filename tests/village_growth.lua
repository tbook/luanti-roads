-- SPDX-License-Identifier: GPL-3.0-or-later
-- Exercise the village provider through the real growth lifecycle and builder.
local fx=dofile('tests/road_destinations_fixture.lua')
local adapter=dofile('src/village_adapter.lua')
local destinations=dofile('src/village_destinations.lua')
local ground=dofile('src/natural_ground.lua')
local w=fx.setup()
local h=w.h
local road=w.target()
local record={id='v1:120,0,0',revision=1,bell={x=124,y=8,z=4},
    extent={minp={x=105,y=-20,z=-10},maxp={x=140,y=30,z=20}},
    buildings={{name='belltower',bounds={minp={x=120,y=-20,z=0},maxp={x=128,y=30,z=8}}}}}
local api={version=1,get=function(id) if id==record.id then return record end end,
    nearby=function() return {records={record},truncated=false} end}
local villages=destinations.new({villages=adapter.new(function() return {villages=api} end),
    access=h.access,surface=fx.surface,ground=ground,owner='country_roads:growth'})
h.providers.road=nil
h.providers.village=villages.providers.village
h.attachments.village=villages.attachments.village
assert(h.run_cycle(road))
local state=h.road(road)
if state.state~='connected' then
    local report=h.growth:inspect(road,'admin')
    local a=state.attempts[#state.attempts]
    error('state='..state.state..' stop='..tostring(state.stop and state.stop.reason)..' result='..tostring(a.result)..' target='..tostring(a.targets[1] and a.targets[1].reason)..' outcome='..tostring(a.targets[1] and a.targets[1].outcome))
end
assert(state.connected.kind=='village')
local claims=h.growth_store:claims_of(road,64)
assert(#claims>0 and claims[1].state=='held')
h.restart()
assert(h.road(road).state=='connected')
print('ok - village growth lifecycle and persistence')

-- The bell can be beyond one growth cycle while a published building is in it.
local other=fx.setup()
local g=other.h
local incoming=other.target()
record={id='v1:300,0,0',revision=1,bell={x=304,y=8,z=4},
    extent={minp={x=100,y=-20,z=-10},maxp={x=320,y=30,z=20}},
    buildings={{name='belltower',bounds={minp={x=300,y=-20,z=0},maxp={x=308,y=30,z=8}}},
        {name='house',bounds={minp={x=108,y=-20,z=-4},maxp={x=116,y=30,z=4}}}}}
local waypoint=destinations.new({villages=adapter.new(function() return {villages=api} end),
    access=g.access,surface=fx.surface,ground=ground,owner='country_roads:growth'})
g.providers.road=nil
g.providers.village=waypoint.providers.village
g.attachments.village=waypoint.attachments.village
assert(g.run_cycle(incoming))
local attempt=g.road(incoming).attempts[1]
assert(attempt.targets[1].mode=='waypoint')
for _,p in ipairs(other.writes) do
    assert(not (p.x>=108 and p.x<=116 and p.z>=-4 and p.z<=4), 'waypoint wrote inside a selected village building')
end
print('ok - village waypoint preserves selected building bounds')

local blocked=fx.setup()
local b=blocked.h
local bid=blocked.target()
record={id='v1:120,0,0',revision=1,bell={x=124,y=8,z=4},
    extent={minp={x=105,y=-20,z=-10},maxp={x=140,y=30,z=20}},
    buildings={{name='belltower',bounds={minp={x=120,y=-20,z=0},maxp={x=128,y=30,z=8}}}}}
local blocked_dest=destinations.new({villages=adapter.new(function() return {villages=api} end),
    access=b.access,surface=fx.surface,ground=ground,owner='country_roads:growth'})
b.providers.road=nil
b.providers.village=blocked_dest.providers.village
b.attachments.village=blocked_dest.attachments.village
b.build_script=function(plan,done,guard)
    -- A changed building plan after planning must stop the synchronous guard.
    record.revision=2
    local status,why=guard(plan)
    assert(status=='fail' and why.code=='stale_destination')
    done(why)
    return {cancel=function() end}
end
assert(b.run_cycle(bid))
assert(b.road(bid).state=='stopped' and b.writes==0)
assert(#b.growth_store:claims_of(bid,64)==0)
print('ok - changed village stops construction without writes or retained claims')
