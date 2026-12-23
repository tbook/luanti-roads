-- SPDX-License-Identifier: GPL-3.0-or-later
-- Arrival at a bell-placed village through the real growth lifecycle (#114):
-- success and persistence, repeated activation, a second road to the same
-- village, protection, interruption and restart. Pure Lua 5.1.
local fx=dofile('tests/road_destinations_fixture.lua')
local adapter=dofile('src/village_adapter.lua')
local destinations=dofile('src/village_destinations.lua')
local function test(name,fn) local ok,e=pcall(fn); if not ok then error('village arrival growth '..name..': '..tostring(e)) end end
local function record() return {id='v1:120,0,0',revision=1,bell={x=124,y=8,z=4},
    extent={minp={x=105,y=-20,z=-10},maxp={x=140,y=30,z=20}},
    buildings={{name='belltower',bounds={minp={x=120,y=-20,z=0},maxp={x=128,y=30,z=8}}},
        {name='house',status='pending',bounds={minp={x=130,y=-20,z=10},maxp={x=136,y=30,z=16}}}}} end
local function world()
    local w=fx.setup(); local h=w.h
    local rec=record()
    local api={version=1,get=function(id) if id==rec.id then return rec end end,
        nearby=function() return {records={rec},truncated=false} end}
    local v=destinations.new({villages=adapter.new(function() return {villages=api} end),access=h.access,surface=fx.surface,ground=dofile('src/natural_ground.lua'),owner='country_roads:growth',
        -- As in init.lua (#113): arrivals already held on a side rank that side last.
        slots=function(id) local list=h.growth_store:claims_with_prefix('village:'..id..'/arrival:',3); return #list,{served={},claims=list} end})
    h.providers.road=nil; h.providers.village=v.providers.village; h.attachments.village=v.attachments.village
    return w,h,rec
end
local function in_building(rec,p)
    for _,b in ipairs(rec.buildings) do
        local q=b.bounds
        if p.x>=q.minp.x and p.x<=q.maxp.x and p.z>=q.minp.z and p.z<=q.maxp.z then return true end
    end
end

test('arrival persists the village, stops the road and never repeats',function()
    local w,h,rec=world(); local road=w.target()
    assert(h.run_cycle(road))
    local s=h.road(road)
    assert(s.state=='connected' and s.connected.kind=='village' and s.connected.id==rec.id,s.state)
    for _,p in ipairs(w.writes) do assert(not in_building(rec,p),'road wrote inside a published building') end
    local claims=h.growth_store:claims_of(road,64); assert(#claims>0 and claims[1].state=='held')
    local writes,builds=h.writes,h.builds
    local id,err=h.growth:extend(road,'admin'); assert(not id and err.code=='not_extendable')
    assert(h.growth:retry(road,'admin')==nil)
    h.restart(); assert(h.road(road).state=='connected')
    id,err=h.growth:extend(road,'admin'); assert(not id and err.code=='not_extendable')
    h.run(); assert(h.writes==writes and h.builds==builds,'repeat activation wrote again')
    assert(#h.growth_store:claims_of(road,64)==#claims)
end)

test('status names the village and the outcome',function()
    local w,h,rec=world(); local road=w.target(); assert(h.run_cycle(road))
    local s=assert(h.growth:status(road))
    assert(s.connected.id==rec.id and s.result=='connected')
    local a=s.attempts[#s.attempts]; assert(a.targets[1].outcome and a.targets[1].mode=='final')
end)

test('a second road may reach the same village at a different arrival',function()
    local w,h,rec=world(); local first=w.target(); assert(h.run_cycle(first))
    local second=w.road({sid='auto:9:9',exit_id='+x:0:30',anchor={x=0,y=0,z=30},direction={x=1,z=0},target={x=48,z=30}})
    assert(h.run_cycle(second))
    local a,b=h.road(first),h.road(second)
    assert(a.state=='connected' and b.state=='connected' and a.connected.id==b.connected.id)
    assert(a.endpoint.x~=b.endpoint.x or a.endpoint.z~=b.endpoint.z)
end)

test('protected arrival terrain is refused without writes or retained claims',function()
    local w,h,rec=world(); local road=w.target()
    h.access.is_protected=function(p) return p.x>=100 and p.x<=145 and p.z>=-20 and p.z<=30 end
    assert(h.run_cycle(road))
    local s=h.road(road)
    assert(s.state~='connected' and s.connected==nil)
    for _,p in ipairs(w.writes) do assert(not (p.x>=100 and p.z>=-20 and p.z<=30),'wrote protected terrain') end
    assert(#h.growth_store:claims_of(road,64)==0)
end)

test('an interrupted arrival is uncertain, keeps its claim and is never replayed',function()
    local w,h,rec=world(); local road=w.target()
    h.build_script=function() return {cancel=function() end} end
    assert(h.growth:extend(road,'admin'))
    h.run_until(function() return h.builds>=1 end)
    h.restart()
    local s=h.road(road); assert(s.state=='uncertain' and s.connected==nil,s.state)
    local claims=h.growth_store:claims_of(road,64)
    local held=false; for _,c in ipairs(claims) do if c.state=='uncertain' and c.kind=='village_arrival' then held=true end end
    assert(held,'arrival claim must stay uncertain')
    local builds=h.builds; h.run()
    assert(h.builds==builds and h.writes==0)
    local id,err=h.growth:retry(road,'admin'); assert(not id and err.code=='not_retryable')
end)
print('ok - 5 village arrival growth tests')
