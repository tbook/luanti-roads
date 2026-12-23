-- SPDX-License-Identifier: GPL-3.0-or-later
-- Bounded village frontage selection and exclusion safety.
local adapter=dofile('src/village_adapter.lua')
local destinations=dofile('src/village_destinations.lua')
local ground=dofile('src/natural_ground.lua')
local policy=dofile('src/growth_policy.lua')
local surface=dofile('src/surface.lua')
local function test(name,fn) local ok,e=pcall(fn); if not ok then error('village destinations '..name..': '..tostring(e)) end end
local record={id='v1:0,0,0',revision=1,bell={x=4,y=8,z=4},tower_origin={x=0,y=0,z=0},
    extent={minp={x=-10,y=-20,z=-10},maxp={x=20,y=30,z=20}},buildings={
        {name='belltower',bounds={minp={x=0,y=-20,z=0},maxp={x=8,y=30,z=8}}},
        {name='house',bounds={minp={x=12,y=-20,z=12},maxp={x=18,y=20,z=18}}}}}
local api={version=1,get=function(id) if id==record.id then return record end end,
    nearby=function() return {records={record},truncated=false} end}
local access={get_node=function(p)
    if p.x==record.bell.x and p.y==record.bell.y and p.z==record.bell.z then return {name='mcl_bells:bell'} end
    if p.y<=0 then return {name='mcl_core:stone'} end
    return {name='air'}
end,is_protected=function() return false end}
local adapter_instance=adapter.new(function() return {villages=api} end)
local d=destinations.new({villages=adapter_instance,access=access,surface=surface,ground=ground,owner='country_roads:growth'})
local function descriptor()
    return assert(d.providers.village:nearby({x=-5,y=0,z=4},100,10)).items[1]
end
test('provider steers at actual bell using the published revision',function()
    local got=descriptor(); assert(got.position.x==4 and got.position.y==8 and got.revision=='1:4:8:4')
    assert(got.direction.x==1 and got.direction.z==0)
    local selected,why=policy.select({road={road_id='r1',endpoint={x=-10,y=0,z=4},preferred={x=1,z=0},
        source={settlement_id='source',exit_id='e0'}},providers={village=d.providers.village},unavailable=function() return nil end})
    assert(selected,why and why.reason)
    assert(selected.scan.providers.village=='ok' and selected.candidates[1].descriptor.kind=='village')
end)
test('disabled optional provider stays absent and waypoint lookup does not read an unloaded bell',function()
    local disabled=destinations.new({villages=adapter_instance,access=access,surface=surface,ground=ground,owner='country_roads:growth',present=function() return false end})
    assert(disabled.providers.village==nil)
    local got=descriptor()
    local old=access.get_node
    access.get_node=function() error('distant bell must not be read during waypoint steering') end
    local attachment,why=d.attachments.village:resolve(got,{mode='waypoint',road_id='road'})
    access.get_node=old
    assert(attachment,why and why.reason)
end)
test('frontage search is bounded, deterministic and excludes every building',function()
    local got=descriptor(); local att=assert(d.attachments.village:resolve(got,{mode='final',road_id='road'}))
    local function terrain()
        return {bounds={min_x=-32,min_z=-32,max_x=32,max_z=32},get_column=function(x,z)
            if x < -32 or x > 32 or z < -32 or z > 32 then return {status='outside'} end
            return {status='ok',ground_y=0}
        end}
    end
    local t=terrain()
    local arrival=assert(att:endpoint(t,{start={x=-10,y=0,z=4}}))
    local p=arrival.goal.resolved
    assert(not (p.x>=0 and p.x<=8 and p.z>=0 and p.z<=8))
    assert(not (p.x>=12 and p.x<=18 and p.z>=12 and p.z<=18))
    local again=assert(att:endpoint(terrain(),{start={x=-10,y=0,z=4}}))
    assert(again.goal.resolved.x==p.x and again.goal.resolved.z==p.z)
    assert(math.abs(p.x-record.extent.minp.x)<=100)
end)
test('positive x and z frontage candidates start beyond each building max bound',function()
    local original=record.buildings
    record.buildings={{name='belltower',bounds={minp={x=0,y=-20,z=0},maxp={x=8,y=30,z=8}}}}
    local function flat()
        return {bounds={min_x=-32,min_z=-32,max_x=32,max_z=32},get_column=function(x,z)
            if x < -32 or x > 32 or z < -32 or z > 32 then return {status='outside'} end
            return {status='ok',ground_y=0}
        end}
    end
    record.bell={x=24,y=8,z=4}
    local xatt=assert(d.attachments.village:resolve(descriptor(),{mode='final',road_id='x'}))
    local xpos=assert(xatt:endpoint(flat(),{start={x=20,y=0,z=4}})).goal.resolved
    assert(xpos.x>8,'positive x approach must be outside building maxp.x')
    record.bell={x=4,y=8,z=24}
    local zatt=assert(d.attachments.village:resolve(descriptor(),{mode='final',road_id='z'}))
    local zpos=assert(zatt:endpoint(flat(),{start={x=4,y=0,z=20}})).goal.resolved
    assert(zpos.z>8,'positive z approach must be outside building maxp.z')
    record.buildings=original
    record.bell={x=4,y=8,z=4}
end)
test('blocked belltower frontage can select a clear frontage at another building',function()
    local got=descriptor(); local att=assert(d.attachments.village:resolve(got,{mode='final',road_id='road'}))
    local terrain={bounds={min_x=-32,min_z=-32,max_x=32,max_z=32},get_column=function(x,z)
        local near_tower=x>=-6 and x<=14 and z>=-6 and z<=14
        if near_tower then return {status='obstacle'} end
        return {status='ok',ground_y=0}
    end}
    local arrival=assert(att:endpoint(terrain,{start={x=-10,y=0,z=4}}))
    local p=arrival.goal.resolved
    assert(p.x>=6 and p.x<=24 and p.z>=6 and p.z<=24)
    assert(not (p.x>=0 and p.x<=8 and p.z>=0 and p.z<=8))
end)
test('selected village bounds block terrain and construction writes',function()
    local got=descriptor(); local att=assert(d.attachments.village:resolve(got,{mode='final',road_id='road'}))
    local raw={get_column=function() return {status='ok',ground_y=0} end}
    local wrapped=att:wrap_terrain(raw)
    assert(wrapped.get_column(4,4).status=='structure' and wrapped.get_column(10,10).status=='ok')
    local terrain={get_column=function() return {status='ok',ground_y=0} end}
    local arrival=assert(att:endpoint(terrain,{start={x=-10,y=0,z=4}}))
    local p,w=arrival.goal.resolved,arrival.walking_patch
    local middle={x=(p.x+w.x)/2,y=p.y,z=(p.z+w.z)/2,kind='road'}
    local plan={endpoints={goal=arrival.goal},writes={middle,{x=4,y=0,z=4}}}
    local state,why=att:guard(plan)
    assert(state=='fail' and why.code=='village_conflict')
    plan.writes={middle}; assert(att:guard(plan)=='ok')
    plan.writes={middle,{x=w.x,y=w.y,z=w.z,kind='road'}}; assert(att:guard(plan)=='fail')
    plan.writes={}; assert(att:guard(plan)=='fail')
    local q={x=14,y=0,z=14}
    assert(destinations.claim_id(record.id,q)==destinations.claim_id(record.id,{x=14,y=0,z=14}))
    assert(destinations.claim_id(record.id,q)~=destinations.claim_id(record.id,{x=15,y=0,z=14}))
end)
test('changed records and truncated global exclusions fail closed',function()
    local got=descriptor(); record.revision=2
    local att,why=d.attachments.village:resolve(got,{mode='final',road_id='road'})
    assert(not att and why.code=='stale_destination')
    record.revision=1
    api.nearby=function() return {records={record},truncated=true} end
    local wrapped,e=adapter_instance:wrap_terrain({bounds={min_x=-1,min_z=-1,max_x=1,max_z=1},get_column=function() return {status='ok'} end})
    assert(not wrapped and e.code=='village_unavailable')
    api.nearby=function() return {records={{id='malformed'}},truncated=false} end
    wrapped,e=adapter_instance:wrap_terrain({bounds={min_x=-1,min_z=-1,max_x=1,max_z=1},get_column=function() return {status='ok'} end})
    assert(not wrapped and e.code=='village_unavailable')
end)
print('ok - 6 Living Villages destination tests')
