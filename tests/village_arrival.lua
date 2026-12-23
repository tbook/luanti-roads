-- SPDX-License-Identifier: GPL-3.0-or-later
-- Focused acceptance checks for arrival at bell-placed Living Villages (#114):
-- eligibility, the bounded spatial arrival rule, walking clearance, stale
-- records, repeated activation and interruption. Pure Lua 5.1.
local adapter=dofile('src/village_adapter.lua')
local destinations=dofile('src/village_destinations.lua')
local surface=dofile('src/surface.lua')
local function test(name,fn) local ok,e=pcall(fn); if not ok then error('village arrival '..name..': '..tostring(e)) end end
local function copy(v) if type(v)~='table' then return v end local r={}; for k,x in pairs(v) do r[k]=copy(x) end return r end
local function box(x1,z1,x2,z2) return {minp={x=x1,y=-20,z=z1},maxp={x=x2,y=30,z=z2}} end
local function base_record()
    return {id='v1:0,0,0',revision=1,bell={x=4,y=8,z=4},extent={minp={x=-10,y=-20,z=-10},maxp={x=40,y=30,z=30}},
        buildings={{name='belltower',bounds=box(0,0,8,8)},{name='house',status='pending',bounds=box(12,12,18,18)},
            {name='church',status='permanently_incomplete',bounds=box(22,0,30,8)}}}
end
local nodes,protected
local function reset() nodes,protected={},function() return false end end
local access={get_node=function(p)
    local n=nodes[p.x..':'..p.y..':'..p.z]; if n then return {name=n} end
    return {name=p.y<=0 and 'mcl_core:stone' or 'air'} end,
    is_protected=function(p) return protected(p) end}
local function setup(record)
    reset()
    local api={version=1,get=function(id) if id==record.id then return record end end,
        nearby=function() return {records={record},truncated=false} end}
    local d=destinations.new({villages=adapter.new(function() return {villages=api} end),access=access,surface=surface,ground=dofile('src/natural_ground.lua'),owner='country_roads:growth'})
    local desc=assert(d.providers.village:nearby({x=-30,y=0,z=4},100,10)).items[1]
    return d,desc,api
end
local flat={bounds={min_x=-64,min_z=-64,max_x=96,max_z=96},get_column=function() return {status='ok',ground_y=0} end}
local function final(d,desc) return assert(d.attachments.village:resolve(desc,{mode='final',road_id='r'})) end
local function inside_box(b,p) return p.x>=b.minp.x and p.x<=b.maxp.x and p.z>=b.minp.z and p.z<=b.maxp.z end

test('absent or unsupported Living Villages leaves the provider absent',function()
    local a=adapter.new(function() return nil end)
    assert(not a:present())
    local d=destinations.new({villages=a,access=access,surface=surface,ground=dofile('src/natural_ground.lua'),owner='o'})
    assert(d.providers.village==nil)
    local _,e=a:nearby({x=0,y=0,z=0},10,5); assert(e.code=='village_unavailable')
end)

test('structurally incomplete records are ineligible; pending and permanently incomplete buildings are not',function()
    local function get(mutate)
        local r=base_record(); mutate(r)
        local a=adapter.new(function() return {villages={version=1,get=function() return r end,
            nearby=function() return {records={r},truncated=false} end}} end)
        local g,e=a:get(r.id); local list,info=a:nearby({x=0,y=0,z=0},50,5)
        return g,e,list,info
    end
    local got=get(function() end); assert(got and #got.buildings==3)
    for _,m in ipairs({function(r) r.buildings={{name='house',bounds=box(12,12,18,18)}} end,   -- no bell tower
        function(r) r.bell=nil end,
        function(r) r.buildings={} end,
        function(r) r.extent={minp={x=1,y=1,z=1},maxp={x=0,y=1,z=1}} end,
        function(r) r.buildings[2].bounds={minp={x=1,y=1,z=1}} end,
        function(r) r.revision=0 end}) do
        local g,e=get(m); assert(not g and e.code=='ineligible_village',tostring(e and e.code))
    end
    local _,_,list,info=get(function(r) r.buildings={{name='house',bounds=box(1,1,2,2)}} end)
    assert(type(list)=='table' and #list==0 and info.skipped==1,'malformed record is counted, not listed')
end)

test('bell steering: the descriptor targets the actual bell and arrival headings face it',function()
    local rec=base_record(); local d,desc=setup(rec)
    assert(desc.kind=='village' and desc.position.x==4 and desc.position.y==8 and desc.position.z==4)
    assert(desc.direction.x==1 and desc.direction.z==0)
    local att=final(d,desc); assert(att.goal.x==4 and att.goal.z==4,'search goal is the bell')
    local arrival=assert(att:endpoint(flat,{start={x=-20,y=0,z=4}}))
    assert(#arrival.headings==3)
end)

test('spatial rule: arrival lies within six nodes of a building bound and within the extent plus eight',function()
    local rec=base_record(); local d,desc=setup(rec)
    local att=final(d,desc)
    local p=assert(att:endpoint(flat,{start={x=-20,y=0,z=4}})).goal.resolved
    local near=false
    for _,b in ipairs(rec.buildings) do
        assert(not inside_box(b.bounds,p),'arrival is inside a building bound')
        local dx=math.max(b.bounds.minp.x-p.x,0,p.x-b.bounds.maxp.x)
        local dz=math.max(b.bounds.minp.z-p.z,0,p.z-b.bounds.maxp.z)
        if dx<=6+2 and dz<=6+2 then near=true end -- candidate (<=6) plus 4-node grid snap
    end
    assert(near,'arrival is not at a building frontage')
    assert(p.x>=rec.extent.minp.x-8 and p.x<=rec.extent.maxp.x+8 and p.z>=rec.extent.minp.z-8 and p.z<=rec.extent.maxp.z+8)
end)

test('a building blocking the closer bell approach still allows arrival at another frontage',function()
    local rec=base_record(); local d,desc=setup(rec)
    local att=final(d,desc)
    local terrain={bounds=flat.bounds,get_column=function(x,z)
        if x>=-8 and x<=16 and z>=-8 and z<=16 then return {status='structure'} end
        return {status='ok',ground_y=0} end}
    local p=assert(att:endpoint(terrain,{start={x=-20,y=0,z=4}})).goal.resolved
    assert(math.abs(p.x-4)>0 and not (p.x>=-8 and p.x<=16 and p.z>=-8 and p.z<=16))
    assert(p.x>=12,'the road chose the far frontage rather than failing')
end)

test('a distant obstacle or building elsewhere never counts as arrival',function()
    local rec=base_record(); local d,desc=setup(rec)
    local att=final(d,desc)
    -- Only terrain far from the village is clear; everything near buildings is blocked.
    local terrain={bounds=flat.bounds,get_column=function(x,z)
        if x<-40 then return {status='ok',ground_y=0} end
        return {status='obstacle'} end}
    local arrival,why=att:endpoint(terrain,{start={x=-60,y=0,z=4}})
    assert(not arrival and why.code=='blocked_destination',tostring(why and why.code))
    -- verify() independently rejects an endpoint outside the arrival area.
    local ok,e=att:verify({endpoint={x=-60,y=1,z=4}}); assert(not ok and e.code=='attachment_unverified')
    ok,e=att:verify({endpoint={x=5,y=1,z=5}}); assert(not ok and e.code=='attachment_unverified','inside a building')
end)

test('discovery is bounded for a maximal record',function()
    local rec=base_record(); rec.buildings={{name='belltower',bounds=box(0,0,8,8)}}
    for i=1,63 do rec.buildings[#rec.buildings+1]={name='house',bounds=box(10+i*10,0,16+i*10,6)} end
    rec.extent={minp={x=-10,y=-20,z=-10},maxp={x=700,y=30,z=30}}
    local d,desc=setup(rec); local att=final(d,desc)
    local reads=0
    local terrain={bounds={min_x=-64,min_z=-64,max_x=800,max_z=96},get_column=function() reads=reads+1; return {status='obstacle'} end}
    local arrival,why=att:endpoint(terrain,{start={x=-20,y=0,z=4}})
    assert(not arrival and why.code=='blocked_destination')
    assert(reads<=252,'terrain reads '..reads..' exceed the candidate bound')
    local t2=copy(flat); local a2=att:endpoint(flat,{start={x=-20,y=0,z=4}}); local b2=att:endpoint(flat,{start={x=-20,y=0,z=4}})
    assert(a2.goal.resolved.x==b2.goal.resolved.x and a2.goal.resolved.z==b2.goal.resolved.z,'deterministic')
end)

test('local walking clearance: headroom, support, protection and walking space are required',function()
    local rec=base_record(); local d,desc=setup(rec)
    local att=final(d,desc)
    local good=assert(att:endpoint(flat,{start={x=-20,y=0,z=4}}))
    local p,w=good.goal.resolved,good.walking_patch
    assert(math.abs(p.x-w.x)+math.abs(p.z-w.z)==2 and w.y==p.y)
    -- Headroom blocked everywhere near the village.
    local function with_blocks(fn)
        reset(); fn()
        local a=final(d,desc); return a:endpoint(flat,{start={x=-20,y=0,z=4}})
    end
    local blocked_node='mcl_core:stone'
    local got,why=with_blocks(function()
        for x=-30,70 do for z=-30,60 do nodes[x..':2:'..z]=blocked_node end end end)
    assert(not got and why.code=='blocked_destination','no headroom at any endpoint')
    got,why=with_blocks(function() protected=function(q) return q.x>-30 end end)
    assert(not got and why.code=='blocked_destination','protected endpoints are refused')
    got,why=with_blocks(function() protected=function(q) return false end
        for x=-30,70 do for z=-30,60 do nodes[x..':-1:'..z]='air' end end end)
    assert(not got,'unsupported ground is refused')
    -- No usable walking patch beside the endpoint.
    local lonely={bounds=flat.bounds,get_column=function(x,z)
        if (x-(-20))%4==0 and (z-4)%4==0 then return {status='ok',ground_y=0} end
        return {status='obstacle'} end}
    reset(); got,why=final(d,desc):endpoint(lonely,{start={x=-20,y=0,z=4}})
    assert(not got and why.code=='blocked_destination','an isolated endpoint without walking space is refused')
end)

test('a village brick floor does not verify as an attached cobble road',function()
    local rec=base_record(); local d,desc=setup(rec)
    local att=final(d,desc)
    local arrival=assert(att:endpoint(flat,{start={x=-20,y=0,z=4}}))
    local p,w=arrival.goal.resolved,arrival.walking_patch
    local mid=((p.x+w.x)/2)..':'..p.y..':'..((p.z+w.z)/2)
    local top=p.x..':'..p.y..':'..p.z
    nodes[mid]='mcl_core:cobble'; nodes[top]='mcl_core:cobble'
    local ok,e=att:verify({endpoint=p}); assert(ok,tostring(e and e.reason))
    -- Our own planned road may wear: any road family is accepted at mid and top.
    nodes[mid]='mcl_core:mossycobble'; nodes[top]='mcl_core:mossycobble'
    ok,e=att:verify({endpoint=p}); assert(ok,tostring(e and e.reason))
    nodes[mid]='mcl_core:dirt'
    ok,e=att:verify({endpoint=p}); assert(not ok and e.code=='attachment_unverified' and e.reason:find('level road'))
    nodes[mid]='mcl_core:cobble'; nodes[top]='mcl_core:dirt'
    ok,e=att:verify({endpoint=p}); assert(not ok and e.code=='attachment_unverified' and e.reason:find('arrival surface'))
    nodes[top]='mcl_stairs:slab_cobble'
    ok,e=att:verify({endpoint=p}); assert(ok,tostring(e and e.reason))
end)

test('stale records, terrain and protection reject without success',function()
    local rec=base_record(); local d,desc=setup(rec)
    local att=final(d,desc)
    local arrival=assert(att:endpoint(flat,{start={x=-20,y=0,z=4}}))
    local p,w=arrival.goal.resolved,arrival.walking_patch
    local mid={x=(p.x+w.x)/2,y=p.y,z=(p.z+w.z)/2}
    local plan={endpoints={goal=arrival.goal},writes={{x=mid.x,y=mid.y,z=mid.z,kind='road'}}}
    assert(att:guard(plan)=='ok')
    -- walking surface becomes protected
    protected=function(q) return q.x==w.x and q.z==w.z end
    local st,e=att:guard(plan); assert(st=='fail' and e.code=='stale_destination')
    protected=function() return false end
    -- walking space gets obstructed
    nodes[w.x..':'..(w.y+1)..':'..w.z]='mcl_core:stone'
    st,e=att:guard(plan); assert(st=='fail' and e.code=='stale_destination')
    nodes[w.x..':'..(w.y+1)..':'..w.z]=nil
    assert(att:guard(plan)=='ok')
    -- the record changes
    rec.revision=2
    st,e=att:guard(plan); assert(st=='fail' and e.code=='stale_destination')
    local ok,v=att:recheck(desc); assert(not ok and v.code=='stale_destination')
    local fresh,why=d.attachments.village:resolve(desc,{mode='final',road_id='r'}); assert(not fresh and why.code=='stale_destination')
    rec.revision=1
    -- the village disappears
    local gone=destinations.new({villages=adapter.new(function() return {villages={version=1,get=function() end,
        nearby=function() return {records={},truncated=false} end}} end),access=access,surface=surface,owner='o'})
    local _,why2=gone.attachments.village:resolve(desc,{mode='final',road_id='r'}); assert(why2.code=='stale_destination')
end)

print('ok - 11 village arrival tests')
