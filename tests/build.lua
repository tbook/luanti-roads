-- SPDX-License-Identifier: GPL-3.0-or-later
local build=dofile('src/build.lua')
local surface=dofile('src/surface.lua')
local function scenario(change)
    local queue,writes={},{}
    local plan={version=1,owner='alice',expectations={
        {x=0,y=-1,z=0,kind='natural',material='mcl_core:stone',protected=true},
        {x=0,y=0,z=0,kind='natural',material='mcl_core:dirt',protected=false},
        {x=0,y=1,z=0,kind='air',protected=false}},
        writes={{x=0,y=0,z=0,kind='road'},{x=0,y=1,z=0,kind='air'}}}
    local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
        load=function() end,classify=surface.classify,has_timer=function() return false end,
        access={get_node=function(p) return {name=p.y==-1 and 'mcl_core:stone' or p.y==0 and 'mcl_core:dirt' or 'air'} end,
            has_metadata=function() return false end,is_protected=function(p) return p.y==-1 end},
        write=function(p,node) writes[#writes+1]={p=p,node=node} end}
    if change then change(plan,ops,writes) end
    local result,metrics
    local job,err=build.new(plan,ops,function(e,m) result=e or 'success'; metrics=m end)
    while #queue>0 do table.remove(queue,1)() end
    return result,metrics,writes,job,err
end
local result,metrics,writes=scenario()
assert(result=='success' and metrics.writes==2 and writes[1].node.name=='mcl_core:cobble')
local function fern_scenario(change)
    local queue,writes={},{}
    local nodes={['0:0:0']='mcl_core:dirt',['0:1:0']='mcl_flowers:double_fern',
        ['0:2:0']='mcl_flowers:double_fern_top'}
    local plan={version=1,owner='alice',expectations={
        {x=0,y=0,z=0,kind='natural',material='mcl_core:dirt',protected=false},
        {x=0,y=1,z=0,kind='replaceable',material='mcl_flowers:double_fern',protected=false},
        {x=0,y=2,z=0,kind='replaceable',material='mcl_flowers:double_fern_top',protected=false}},
        writes={{x=0,y=0,z=0,kind='road'}, {x=0,y=1,z=0,kind='air'}, {x=0,y=2,z=0,kind='air'}}}
    local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
        load=function() end,classify=surface.classify,has_timer=function() return false end,
        access={get_node=function(p) local name=nodes[p.x..':'..p.y..':'..p.z]; return name and {name=name} end,
            has_metadata=function(p) return p.metadata or false end,
            is_protected=function(p) return p.protected or false end},
        write=function(p,node) writes[#writes+1]={p=p,node=node} end}
    if change then change(plan,ops,nodes) end
    local result
    local job,err=build.new(plan,ops,function(e) result=e or 'success' end)
    while #queue>0 do table.remove(queue,1)() end
    return result,writes,job,err
end
result,writes=fern_scenario()
assert(result=='success' and #writes==3 and writes[2].node.name=='air' and writes[3].node.name=='air')
for _,change in ipairs({
    function(_,ops) ops.access.has_metadata=function(p) return p.y==1 end end,
    function(_,ops) ops.access.has_metadata=function(p) return p.y==2 end end,
    function(_,ops) ops.access.is_protected=function(p) return p.y==1 end end,
    function(_,ops) ops.access.is_protected=function(p) return p.y==2 end end,
}) do
    local stale,performed=fern_scenario(change)
    assert(stale.code=='stale_plan' and #performed==0)
end
-- Snow melted after the survey: the support remains solid and the planned
-- clear is still performed, even if its snow node is already gone.
local function snow_scenario(change)
    return scenario(function(plan,ops,w)
        plan.expectations[1].material='mcl_core:dirt_with_grass_snow'
        plan.expectations[2].material='mcl_core:dirt_with_grass_snow'
        plan.expectations[3].kind='replaceable'
        plan.expectations[3].material='mcl_core:snow'
        ops.access.get_node=function(p)
            return {name=p.y<1 and 'mcl_core:dirt_with_grass' or 'air'}
        end
        if change then change(plan,ops,w) end
    end)
end
result,metrics,writes=snow_scenario()
assert(result=='success' and metrics.writes==2 and writes[2].node.name=='air')
for _,change in ipairs({
    function(_,ops) ops.access.is_protected=function() return true end end,
    function(_,ops) ops.access.has_metadata=function() return true end end,
    function(_,ops) ops.has_timer=function() return true end end,
    function(plan) plan.writes[2]=nil end, -- never accept occupied headroom without a clear
    function(_,ops) ops.access.get_node=function(p)
        return {name=p.y<1 and 'mcl_core:dirt_with_grass' or 'mcl_flowers:poppy'}
    end end,
}) do
    local stale,_,performed=snow_scenario(change)
    assert(stale.code=='stale_plan' and #performed==0)
end
-- A planned-clear plant (a brown mushroom, #113 playtest) that vanished is accepted too.
result,metrics,writes=snow_scenario(function(plan)
    plan.expectations[1].material='mcl_core:dirt_with_grass'
    plan.expectations[2].material='mcl_core:dirt_with_grass'
    plan.expectations[3].material='mcl_mushrooms:mushroom_brown'
end)
assert(result=='success' and metrics.writes==2 and writes[2].node.name=='air')
local reverse,_,performed=scenario(function(plan,ops)
    plan.expectations[1].material='mcl_core:dirt_with_grass'
    ops.access.get_node=function(p) return {name=p.y==-1 and 'mcl_core:dirt_with_grass_snow'
        or p.y==0 and 'mcl_core:dirt' or 'air'} end
end)
assert(reverse.code=='stale_plan' and #performed==0)
-- Grass can decay to dirt while a route is being built. Keep all of the
-- ordinary metadata, protection, and timer checks around this allowance.
local function decay_scenario(change)
    return scenario(function(plan,ops,w)
        plan.expectations[2].material='mcl_core:dirt_with_grass'
        ops.access.get_node=function(p)
            return {name=p.y==-1 and 'mcl_core:stone' or p.y==0 and 'mcl_core:dirt' or 'air'}
        end
        if change then change(plan,ops,w) end
    end)
end
local decayed,_,decayed_writes=decay_scenario()
assert(decayed=='success' and #decayed_writes==2)
for _,change in ipairs({
    function(_,ops) ops.access.has_metadata=function(p) return p.y==0 end end,
    function(_,ops) ops.access.is_protected=function(p) return p.y==0 end end,
    function(_,ops) ops.has_timer=function(p) return p.y==0 end end,
    function(_,ops) ops.access.get_node=function(p)
        return {name=p.y==-1 and 'mcl_core:stone' or p.y==0 and 'mcl_core:coarse_dirt' or 'air'}
    end end,
}) do
    local stale,_,no_writes=decay_scenario(change)
    assert(stale.code=='stale_plan' and #no_writes==0)
end
local diagnostic,_,diagnostic_writes=scenario(function(_,ops)
    ops.access.get_node=function(p)
        return {name=p.y==-1 and 'mcl_core:stone' or p.y==0 and 'mcl_core:water_source' or 'air',param2=7}
    end
end)
assert(diagnostic.code=='stale_plan' and #diagnostic_writes==0)
assert(diagnostic.reason:find('expected kind=natural material=mcl_core:dirt node_param2=unknown protected=false',1,true))
assert(diagnostic.reason:find('actual name=mcl_core:water_source param2=7 classification=water material=mcl_core:water_source',1,true))
local unavailable,_,unavailable_writes=scenario(function(_,ops)
    ops.access.get_node=function() return nil end
    ops.access.has_metadata=function() return nil end
    ops.access.is_protected=function() return nil end
end)
assert(unavailable.code=='stale_plan' and #unavailable_writes==0)
assert(unavailable.reason:find('actual name=unknown param2=unknown classification=unknown material=unknown',1,true))
assert(unavailable.reason:find('metadata=unknown protected=unknown',1,true))
local occupied,_,none=scenario(function(_,ops)
    ops.access.get_node=function(p) return {name=p.y==-1 and 'mcl_core:stone'
        or p.y==0 and 'mcl_core:dirt' or 'mcl_core:snow'} end
end)
assert(occupied.code=='stale_plan' and #none==0)
for _,change in ipairs({
    function(_,ops) ops.access.get_node=function() return nil end end,
    function(_,ops) ops.access.has_metadata=function() return true end end,
    function(_,ops) ops.access.is_protected=function() return true end end,
    function(_,ops) ops.access.get_node=function() return {name='mcl_core:stone'} end end,
    function(_,ops) ops.has_timer=function() return true end end,
}) do
    local e,_,w=scenario(change); assert(e.code=='stale_plan' and #w==0)
end
local e,_,w=scenario(function(_,ops) ops.load=function() error('load error') end end)
assert(e.code=='build_failed' and #w==0)
e,metrics,w=scenario(function(_,ops,writes)
    ops.write=function(p,node) if #writes==1 then error('write error') end; writes[#writes+1]={p=p,node=node} end
end)
assert(e.code=='partial_build' and #w==1 and metrics.writes==1)
local _,_,_,job,err=scenario(function(plan) for i=1,10001 do plan.writes[i]={} end end)
assert(not job and err.code=='write_budget')
local _,_,_,limited,limit_error=scenario(function(plan) for i=1,50001 do plan.expectations[i]={} end end)
assert(not limited and limit_error.code=='write_budget')
local _,_,_,boundary,boundary_error=scenario(function(plan,ops)
    local expectation=plan.expectations[1]
    local write=plan.writes[1]
    for i=1,50000 do plan.expectations[i]=expectation end
    for i=1,10000 do plan.writes[i]=write end
    -- Verify acceptance without executing 10,000 duplicate fixture writes.
    ops.after=function() end
end)
assert(boundary and not boundary_error)
for _,change in ipairs({
    function(plan) plan.version=2 end,
    function(plan) plan.endpoints={start={connector={}}} end,
    function(plan) plan.request={provenance={goal={connector={}}}} end,
}) do
    local _,_,w,job,e=scenario(change)
    assert(not job and e.code=='build_failed' and #w==0)
end
local function connector_scenario(change)
    return scenario(function(plan,ops,w)
        local p={x=1,y=0,z=0,name='mcl_stairs:stair_cobble',param2=1,
            has_metadata=false,protected=false}
        local support={x=2,y=0,z=0,name='mcl_core:stone',param2=0,has_metadata=false,protected=false}
        local clear={x=3,y=0,z=0,name='air',param2=0,has_metadata=false,protected=false}
        local c={version=1,preserved={p,support,clear}}
        plan.version=2; plan.connector_version=1
        plan.endpoints={start={connector=c}}
        plan.request={provenance={start={connector=c}}}
        plan.expectations[#plan.expectations+1]=p
        plan.expectations[#plan.expectations+1]=support
        plan.expectations[#plan.expectations+1]=clear
        local get=ops.access.get_node
        ops.access.get_node=function(pos)
            if pos.x==1 then return {name=p.name,param2=1} end
            if pos.x==2 then return {name=support.name,param2=0} end
            if pos.x==3 then return {name=clear.name,param2=0} end
            return get(pos)
        end
        if change then change(plan,ops,w) end
    end)
end
result,metrics,writes=connector_scenario()
assert(result=='success' and #writes==2)
local legacy=dofile('tests/legacy_build_gate.lua')
local scheduled=0
assert(not legacy({version=2,connector_version=1,owner='alice',writes={{x=0,y=0,z=0}},
    expectations={},endpoints={start={connector={version=1}}}}, {after=function() scheduled=scheduled+1 end}))
assert(scheduled==0, 'version-one builder must reject connector plan before scheduling')
assert(legacy({version=1,owner='alice',writes={},expectations={}}, {after=function() scheduled=scheduled+1 end}))
assert(scheduled==1, 'legacy gate fixture must accept an ordinary version-one plan')
for _,change in ipairs({
    function(_,ops) local get=ops.access.get_node; ops.access.get_node=function(p)
        if p.x==1 then return {name='mcl_stairs:stair_cobble',param2=2} end
        return get(p)
    end end,
    function(_,ops) local meta=ops.access.has_metadata; ops.access.has_metadata=function(p)
        return p.x==1 or meta(p)
    end end,
    function(_,ops) local timer=ops.has_timer; ops.has_timer=function(p)
        return p.x==1 or timer(p)
    end end,
    function(_,ops) local get=ops.access.get_node; ops.access.get_node=function(p)
        if p.x==2 then return {name='air',param2=0} end; return get(p)
    end end,
    function(_,ops) local get=ops.access.get_node; ops.access.get_node=function(p)
        if p.x==3 then return {name='mcl_core:stone',param2=0} end; return get(p)
    end end,
    function(_,ops) local protected=ops.access.is_protected; ops.access.is_protected=function(p)
        return p.x==2 or protected(p)
    end end,
}) do
    local stale,_,performed=connector_scenario(change)
    assert(stale.code=='stale_plan' and #performed==0)
end
for _,change in ipairs({
    function(plan) plan.connector_version=nil end,
    function(plan) plan.connector_version=2 end,
    function(plan) plan.expectations[4]=nil end,
    function(plan) plan.writes[#plan.writes+1]={x=1,y=0,z=0,kind='road'} end,
    function(plan) plan.expectations[#plan.expectations+1]=plan.expectations[4] end,
    function(plan) plan.request.provenance.start.connector={version=1,preserved={{x=9,y=0,z=0,
        name='mcl_core:stone',param2=0,has_metadata=false,protected=false}}} end,
}) do
    local _,_,performed,job,e=connector_scenario(change)
    assert(not job and e.code=='build_failed' and #performed==0)
end
print('ok - construction scenarios, stale connector checks and version rejection')

-- Optional coordination guard: ok proceeds, fail writes nothing, defer reloads
-- the blocks and asks again later, and a guard fault is a zero-write failure.
do
    local function guarded(verdicts,change)
        local verdicts_index,loads,delays=0,0,{}
        local result,metrics
        local r,m,writes,job,err=scenario(function(plan,ops,w)
            ops.load=function() loads=loads+1 end
            local original=ops.after
            local pending={}
            ops.after=function(delay,fn) delays[#delays+1]=delay; original(delay,fn) end
            ops.guard=function(p)
                assert(p.writes)
                verdicts_index=verdicts_index+1
                local v=verdicts[verdicts_index] or verdicts[#verdicts]
                if type(v)=='function' then return v() end
                return unpack(v)
            end
            if change then change(plan,ops,w) end
        end)
        return r,m,writes,loads,delays,verdicts_index
    end
    local r,m,writes=guarded({{'ok'}})
    assert(r=='success' and m.writes==2 and #writes==2)
    r,m,writes=guarded({{'fail',{code='towns_conflict',reason='settlement'}}})
    assert(r.code=='towns_conflict' and #writes==0)
    r,m,writes=guarded({{'bad'}})
    assert(r.code=='build_failed' and #writes==0)
    r,m,writes=guarded({function() error('boom') end})
    assert(r.code=='build_failed' and #writes==0)
    local loads,delays,calls
    r,m,writes,loads,delays,calls=guarded({{'defer'},{'defer'},{'ok'}})
    assert(r=='success' and #writes==2 and calls==3 and loads==6)
    local ones=0; for _,d in ipairs(delays) do if d==1 then ones=ones+1 end end
    assert(ones==2)
    r,m,writes,loads,delays,calls=guarded({{'defer'},{'fail',{code='towns_busy',reason='busy'}}})
    assert(r.code=='towns_busy' and #writes==0 and calls==2)
    -- A stale plan is still rejected after the guard passes, with zero writes.
    r,m,writes=guarded({{'ok'}},function(_,ops) ops.access.is_protected=function() return true end end)
    assert(r.code=='stale_plan' and #writes==0)
    -- Cancelling while deferred stops everything.
    local queue,wrote={},0
    local plan={version=1,owner='alice',expectations={{x=0,y=0,z=0,kind='natural',material='mcl_core:dirt',protected=false}},
        writes={{x=0,y=0,z=0,kind='road'}}}
    local finished
    local job=assert(build.new(plan,{now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
        load=function() end,classify=surface.classify,has_timer=function() return false end,guard=function() return 'defer' end,
        access={get_node=function() return {name='mcl_core:dirt'} end,has_metadata=function() return false end,
            is_protected=function() return false end},write=function() wrote=wrote+1 end},function() finished=true end))
    for _=1,3 do table.remove(queue,1)() end
    job:cancel(); while #queue>0 do table.remove(queue,1)() end
    assert(not finished and wrote==0)
end
print('ok - construction guard scenarios')

-- Shaped road writes: only allowlisted names and param2 values reach the write op.
do
    local function shaped(change) return scenario(function(plan,ops,w) if change then change(plan,ops,w) end end) end
    local r,m,w=shaped(function(plan) plan.writes[1].name='mcl_stairs:stair_cobble'; plan.writes[1].param2=3 end)
    assert(r=='success' and m.writes==2 and w[1].node.name=='mcl_stairs:stair_cobble' and w[1].node.param2==3)
    r,m,w=shaped(function(plan) plan.writes[1].name='mcl_stairs:stair_cobble' end)
    assert(r=='success' and w[1].node.name=='mcl_stairs:stair_cobble' and w[1].node.param2==0)
    r,m,w=shaped(function(plan) plan.writes[1].name='mcl_stairs:slab_cobble'; plan.writes[1].param2=0 end)
    assert(r=='success' and w[1].node.name=='mcl_stairs:slab_cobble' and w[1].node.param2==0)
    r,m,w=shaped(function(plan) plan.writes[1].name='mcl_core:cobble'; plan.writes[1].param2=0 end)
    assert(r=='success' and w[1].node.name=='mcl_core:cobble' and w[1].node.param2==0)
    for _,change in ipairs({
        function(plan) plan.writes[1].name='mcl_stairs:slab_cobble_top' end,
        function(plan) plan.writes[1].name='mcl_stairs:slab_cobble_double' end,
        function(plan) plan.writes[1].name='mcl_stairs:stair_cobble_top' end,
        function(plan) plan.writes[1].name='mcl_core:stone' end,
        function(plan) plan.writes[1].name='' end,
        function(plan) plan.writes[1].name=7 end,
        function(plan) plan.writes[1].name='mcl_stairs:slab_cobble'; plan.writes[1].param2=1 end,
        function(plan) plan.writes[1].name='mcl_stairs:stair_cobble'; plan.writes[1].param2=4 end,
        function(plan) plan.writes[1].name='mcl_stairs:stair_cobble'; plan.writes[1].param2=-1 end,
        function(plan) plan.writes[1].name='mcl_stairs:stair_cobble'; plan.writes[1].param2=1.5 end,
        function(plan) plan.writes[1].name='mcl_stairs:stair_cobble'; plan.writes[1].param2='1' end,
        function(plan) plan.writes[1].name='mcl_core:cobble'; plan.writes[1].param2=1 end,
        function(plan) plan.writes[1].param2=1 end, -- param2 without a name
        function(plan) plan.writes[2].name='air' end,
        function(plan) plan.writes[2].param2=0 end,
        function(plan) plan.writes[#plan.writes+1]={x=1,y=0,z=0,kind='fill',material='mcl_core:dirt',name='mcl_core:dirt'} end,
        function(plan) plan.writes[#plan.writes+1]={x=1,y=0,z=0,kind='fill',material='mcl_core:dirt',param2=0} end,
    }) do
        local _,_,w,job,e=shaped(change)
        assert(not job and e.code=='build_failed' and #w==0)
    end
    -- Version 2 connector plans accept shaped interior roads, but a shaped write
    -- in a connector transition column is rejected by the builder.
    local r2,_,w2=connector_scenario(function(plan) plan.writes[1].name='mcl_stairs:stair_cobble' end)
    assert(r2=='success' and w2[1].node.name=='mcl_stairs:stair_cobble' and w2[1].node.param2==0)
    local _,_,w,job,e=connector_scenario(function(plan)
        plan.endpoints.start.connector.transition={surfaces={{x=0,y=0,z=0}}}
        plan.writes[1].name='mcl_stairs:stair_cobble'
    end)
    assert(not job and e.code=='build_failed' and e.reason:find('connector transition column') and #w==0)
    _,_,w,job,e=connector_scenario(function(plan)
        plan.endpoints.start.connector.transition={surfaces={{x=0,y=0,z=0}}}
        plan.writes[1].name='mcl_core:cobble'
    end)
    assert(not job and e.code=='build_failed' and #w==0)
    r2,_,w2=connector_scenario(function(plan)
        plan.endpoints.start.connector.transition={surfaces={{x=5,y=0,z=5}}}
        plan.writes[1].name='mcl_stairs:slab_cobble'
    end)
    assert(r2=='success' and w2[1].node.name=='mcl_stairs:slab_cobble')
end
print('ok - shaped road write acceptance and rejection')

-- Replaceable plants: the planned material comes from classify, as the planner
-- stores it. The world node at y=1 is the raw name read at build time.
local function plant_scenario(planned,world,change)
    return scenario(function(plan,ops,w)
        plan.expectations[3]={x=0,y=1,z=0,kind='replaceable',
            material=surface.classify({name=planned},false).material,protected=false}
        local base=ops.access.get_node
        ops.access.get_node=function(p) if p.y==1 then return {name=world} end return base(p) end
        if change then change(plan,ops,w) end
    end)
end
for _,name in ipairs({'seasons:tallgrass_spring','seasons:tallgrass_winter','seasons:oak_leaves_spring',
    'seasons:oak_leaves_fall_red','seasons:oak_leaves_fall_yellow','seasons:oak_leaves_winter',
    'seasons:oak_leaves_winter_orphan','seasons:dark_oak_leaves_winter','seasons:birch_leaves_fall',
    'seasons:spruce_leaves_winter','seasons:mcl_flowers_poppy_dormant','seasons:mcl_flowers_fern_dormant',
    'mcl_flowers:tallgrass','mcl_core:leaves','mcl_farming:sweet_berry_bush_0',
    'mcl_farming:sweet_berry_bush_3'}) do
    local result,_,performed=plant_scenario(name,name)
    assert(result=='success' and #performed==2 and performed[2].node.name=='air',name)
    for _,change in ipairs({
        function(_,ops) ops.access.has_metadata=function(p) return p.y==1 end end,
        function(_,ops) ops.access.is_protected=function(p) return p.y==1 end end,
        function(_,ops) ops.has_timer=function(p) return p.y==1 end end,
    }) do
        local stale,_,none=plant_scenario(name,name,change)
        assert(stale.code=='stale_plan' and #none==0,name)
    end
end
-- Season swaps and berry growth of the same plant between planning and
-- construction are not stale; a different plant still is.
for _,pair in ipairs({
    {'seasons:tallgrass_winter','mcl_flowers:tallgrass'},
    {'mcl_flowers:tallgrass','seasons:tallgrass_spring'},
    {'seasons:oak_leaves_winter','mcl_core:leaves'},
    {'mcl_core:leaves','seasons:oak_leaves_fall_red'},
    {'mcl_farming:sweet_berry_bush_0','mcl_farming:sweet_berry_bush_2'},
    {'seasons:mcl_flowers_poppy_dormant','mcl_flowers:poppy'},
}) do
    local result,_,performed=plant_scenario(pair[1],pair[2])
    assert(result=='success' and #performed==2,pair[1]..' to '..pair[2])
end
local other,_,none=plant_scenario('seasons:tallgrass_winter','mcl_flowers:poppy')
assert(other.code=='stale_plan' and #none==0)
-- Seasonal grass under the road: a season change is accepted in either direction,
-- while a timer on the same ground is still stale.
local function grass_scenario(planned,world,change)
    return scenario(function(plan,ops,w)
        plan.expectations[2].material=surface.classify({name=planned},false).material
        ops.access.get_node=function(p)
            return {name=p.y==-1 and 'mcl_core:stone' or p.y==0 and world or 'air'}
        end
        if change then change(plan,ops,w) end
    end)
end
for _,pair in ipairs({
    {'seasons:dirt_with_grass_winter','mcl_core:dirt_with_grass'},
    {'mcl_core:dirt_with_grass','seasons:dirt_with_grass_spring'},
}) do
    local result,_,performed=grass_scenario(pair[1],pair[2])
    assert(result=='success' and #performed==2,pair[1]..' to '..pair[2])
end
local grass_timer,_,grass_none=grass_scenario('seasons:dirt_with_grass_winter','seasons:dirt_with_grass_winter',
    function(_,ops) ops.has_timer=function(p) return p.y==0 end end)
assert(grass_timer.code=='stale_plan' and #grass_none==0)
print('ok - seasons and sweet berry plants build, swap and stay guarded')

-- Seasons leaf swaps keep param2 (seasons leaf_update.lua swap_node), so a swap
-- with the same param2 is not stale. A different param2 is still stale.
local function leaf_param2_scenario(planned,planned_p2,world,world_p2)
    local entry=surface.classify({name=planned,param2=planned_p2},false)
    return scenario(function(plan,ops)
        plan.expectations[3]={x=0,y=1,z=0,kind='replaceable',material=entry.material,
            node_param2=entry.node_param2,protected=false}
        local base=ops.access.get_node
        ops.access.get_node=function(p)
            if p.y==1 then return {name=world,param2=world_p2} end
            return base(p)
        end
    end)
end
for _,pair in ipairs({
    {'mcl_core:leaves','seasons:oak_leaves_winter'},
    {'seasons:oak_leaves_fall_red','mcl_core:leaves'},
    {'mcl_core:birchleaves_orphan','seasons:birch_leaves_winter_orphan'},
}) do
    local result,_,performed=leaf_param2_scenario(pair[1],5,pair[2],5)
    assert(result=='success' and #performed==2,pair[1]..' to '..pair[2])
    local stale,_,none=leaf_param2_scenario(pair[1],5,pair[2],6)
    assert(stale.code=='stale_plan' and #none==0,pair[1]..' with changed param2')
end
print('ok - seasons leaf swaps keep param2 and stay guarded')

-- Double plants: each half is a separate expectation. The planned material is
-- classify's canonical name; the world holds the raw names read at build time.
local function tall_scenario(planned_bottom,planned_top,world_bottom,world_top,change)
    local queue,writes={},{}
    local nodes={['0:0:0']='mcl_core:dirt',['0:1:0']=world_bottom,['0:2:0']=world_top}
    local plan={version=1,owner='alice',expectations={
        {x=0,y=0,z=0,kind='natural',material='mcl_core:dirt',protected=false},
        {x=0,y=1,z=0,kind='replaceable',material=surface.classify({name=planned_bottom},false).material,protected=false},
        {x=0,y=2,z=0,kind='replaceable',material=surface.classify({name=planned_top},false).material,protected=false}},
        writes={{x=0,y=0,z=0,kind='road'},{x=0,y=1,z=0,kind='air'},{x=0,y=2,z=0,kind='air'}}}
    local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
        load=function() end,classify=surface.classify,has_timer=function() return false end,
        access={get_node=function(p) local name=nodes[p.x..':'..p.y..':'..p.z]; return name and {name=name} end,
            has_metadata=function() return false end,
            is_protected=function() return false end},
        write=function(p,node) writes[#writes+1]={p=p,node=node} end}
    if change then change(plan,ops,nodes) end
    local result
    local job,err=build.new(plan,ops,function(e) result=e or 'success' end)
    while #queue>0 do table.remove(queue,1)() end
    return result,writes,job,err
end
for _,pair in ipairs({
    {'mcl_flowers:double_fern','mcl_flowers:double_fern_top'},
    {'mcl_flowers:double_grass','mcl_flowers:double_grass_top'},
    {'seasons:double_grass_winter','seasons:double_grass_top_winter'},
    {'seasons:double_grass_spring','seasons:double_grass_top_spring'},
}) do
    local result,writes=tall_scenario(pair[1],pair[2],pair[1],pair[2])
    assert(result=='success' and #writes==3 and writes[2].node.name=='air' and writes[3].node.name=='air',pair[1])
    for _,change in ipairs({
        function(_,ops) ops.access.has_metadata=function(p) return p.y==1 end end,
        function(_,ops) ops.access.has_metadata=function(p) return p.y==2 end end,
        function(_,ops) ops.access.is_protected=function(p) return p.y==1 end end,
        function(_,ops) ops.access.is_protected=function(p) return p.y==2 end end,
        function(_,ops) ops.has_timer=function(p) return p.y==1 end end,
        function(_,ops) ops.has_timer=function(p) return p.y==2 end end,
        function(_,ops,nodes) nodes['0:2:0']=nil end, -- top half missing
        function(_,_,nodes) nodes['0:2:0']='mcl_flowers:tallgrass' end, -- top half mismatched
    }) do
        local stale,performed=tall_scenario(pair[1],pair[2],pair[1],pair[2],change)
        assert(stale.code=='stale_plan' and #performed==0,pair[1])
    end
end
-- A season change between planning and construction swaps both halves; a
-- half-changed plant (one swapped, one not) is still the same plant.
for _,swap in ipairs({
    {'mcl_flowers:double_grass','mcl_flowers:double_grass_top','seasons:double_grass_winter','seasons:double_grass_top_winter'},
    {'seasons:double_grass_winter','seasons:double_grass_top_winter','mcl_flowers:double_grass','mcl_flowers:double_grass_top'},
    {'mcl_flowers:double_grass','mcl_flowers:double_grass_top','seasons:double_grass_winter','mcl_flowers:double_grass_top'},
}) do
    local result,writes=tall_scenario(swap[1],swap[2],swap[3],swap[4])
    assert(result=='success' and #writes==3,swap[3]..' with '..swap[4])
end
-- A different double plant in the top half is still stale.
local other,_,none=tall_scenario('mcl_flowers:double_grass','mcl_flowers:double_grass_top',
    'mcl_flowers:double_grass','mcl_flowers:double_fern_top')
assert(other.code=='stale_plan' and #none==0)
print('ok - double grass and seasonal double plants build, swap and stay guarded')

-- Floating trunk tops above a built column (issue 96).
do
    local trunks=surface.trunk_nodes
    assert(trunks['mcl_core:tree'] and trunks['mcl_core:darktree_bark'] and trunks['mcl_mangrove:mangrove_tree'])
    assert(not trunks['mcl_core:leaves'] and not trunks['mcl_core:leaves_orphan']
        and not trunks['seasons:oak_leaves_fall_red'] and not trunks['mcl_core:dirt'])
    local function run(column,opts)
        opts=opts or {}
        local writes={}
        local plan={owner='alice',writes={{x=0,y=0,z=0,kind='road'},{x=0,y=1,z=0,kind='air'},
            {x=0,y=2,z=0,kind='air'},{x=0,y=3,z=0,kind='air'}}}
        local ops={trunks=trunks,
            access={get_node=function(p) local n=column[p.y]; return n and {name=n} end,
                has_metadata=function(p) return opts.meta==p.y end,
                is_protected=function(p) return opts.protected==p.y end},
            write=function(p,node) writes[#writes+1]=p.y..':'..node.name end}
        return build.clear_trunks(plan,ops),writes
    end
    local n,w=run({[4]='mcl_core:tree',[5]='mcl_core:tree',[6]='mcl_core:leaves',[7]='mcl_core:tree'})
    assert(n==2 and w[1]=='4:air' and w[2]=='5:air')
    n=run({[4]='air',[5]='mcl_core:tree'}); assert(n==0)
    n=run({}); assert(n==0)
    local tall={}
    for y=4,20 do tall[y]='mcl_core:tree' end
    n=run(tall); assert(n==8)
    n,w=run({[4]='mcl_core:tree',[5]='mcl_core:tree'},{protected=5}); assert(n==1)
    n=run({[4]='mcl_core:tree',[5]='mcl_core:tree'},{meta=4}); assert(n==0)
    assert(build.clear_trunks({writes={{x=0,y=0,z=0,kind='road'}}},{access={}})==0)
end

-- Trunk pass integration through build.new (issue 96).
do
    local trunks=surface.trunk_nodes
    -- columns: list of {x=, air_top=, above={[y]=name}}; world below/at air_top is dirt/air.
    local function integrate(columns,hooks)
        hooks=hooks or {}
        local queue,log,world={},{},{}
        local plan={version=1,owner='alice',expectations={},writes={}}
        for _,c in ipairs(columns) do
            world[c.x..':0']='mcl_core:dirt'
            plan.expectations[#plan.expectations+1]={x=c.x,y=0,z=0,kind='natural',material='mcl_core:dirt',protected=false}
            plan.writes[#plan.writes+1]={x=c.x,y=0,z=0,kind='road'}
            for y=1,c.air_top do
                world[c.x..':'..y]='air'
                plan.expectations[#plan.expectations+1]={x=c.x,y=y,z=0,kind='air',protected=false}
                plan.writes[#plan.writes+1]={x=c.x,y=y,z=0,kind='air'}
            end
            for y,name in pairs(c.above) do world[c.x..':'..y]=name end
        end
        local function reading(p) return p.y>=1 and not (world[p.x..':'..p.y]==nil) end
        local planned={}
        for _,e in ipairs(plan.expectations) do planned[e.x..':'..e.y]=true end
        local function trunk_pass(p) return not planned[p.x..':'..p.y] end
        local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
            load=function() end,classify=surface.classify,has_timer=function() return false end,trunks=trunks,
            access={get_node=function(p)
                    if hooks.get_node and trunk_pass(p) then error('boom') end
                    local n=world[p.x..':'..p.y]; return n and {name=n} end,
                has_metadata=function(p)
                    if hooks.has_metadata and trunk_pass(p) then error('boom') end
                    return false end,
                is_protected=function(p)
                    if hooks.is_protected and trunk_pass(p) then error('boom') end
                    return false end},
            write=function(p,node)
                if hooks.write and trunk_pass(p) then error('boom') end
                log[#log+1]={y=p.y,x=p.x,name=node.name,trunk=trunk_pass(p)}
                world[p.x..':'..p.y]=node.name end}
        local result
        local job=build.new(plan,ops,function(e,m) result=e or 'success' end)
        assert(job)
        while #queue>0 do table.remove(queue,1)() end
        return result,log,world
    end
    local function trunk_writes(log) local n=0; for _,w in ipairs(log) do if w.trunk then n=n+1 end end; return n end
    -- Removal happens after every planned write.
    local result,log,world=integrate({{x=0,air_top=3,above={[4]='mcl_core:tree',[5]='mcl_core:tree',[6]='mcl_core:leaves'}}})
    assert(result=='success' and trunk_writes(log)==2 and world['0:4']=='air' and world['0:6']=='mcl_core:leaves')
    local seen_trunk=false
    for _,w in ipairs(log) do
        if w.trunk then seen_trunk=true else assert(not seen_trunk,'planned write after trunk clear') end
    end
    -- Throwing hooks in the trunk pass still finish successfully.
    for _,hook in ipairs({'get_node','has_metadata','is_protected','write'}) do
        local r,l=integrate({{x=0,air_top=3,above={[4]='mcl_core:tree',[5]='mcl_core:tree'}}},{[hook]=true})
        assert(r=='success',hook..' -> '..tostring(r))
        assert(trunk_writes(l)==0)
    end
    -- Max-top: air writes above road y+3 start the pass above them.
    result,log,world=integrate({{x=0,air_top=4,above={[5]='mcl_core:tree',[6]='mcl_core:tree'}}})
    assert(result=='success' and trunk_writes(log)==2 and world['0:5']=='air' and world['0:6']=='air')
    -- A trunk inside the cleared span (not above it) is not treated as a start.
    -- Two columns with different tops: each uses its own maximum.
    result,log,world=integrate({
        {x=0,air_top=4,above={[5]='mcl_core:tree'}},
        {x=5,air_top=3,above={[4]='mcl_core:tree',[5]='mcl_core:tree'}}})
    assert(result=='success' and trunk_writes(log)==3)
    assert(world['0:5']=='air' and world['5:4']=='air' and world['5:5']=='air')
    -- Reversed order guards against first-seen or global maxima.
    result,log,world=integrate({
        {x=5,air_top=3,above={[4]='mcl_core:tree',[5]='mcl_core:tree'}},
        {x=0,air_top=4,above={[5]='mcl_core:tree'}}})
    assert(result=='success' and trunk_writes(log)==3)
end

-- Write failure in the trunk pass stops that column but is not an error.
do
    local writes,fails={},0
    local plan={owner='alice',writes={{x=0,y=0,z=0,kind='road'},{x=3,y=0,z=0,kind='road'}}}
    local ops={trunks=surface.trunk_nodes,
        access={get_node=function() return {name='mcl_core:tree'} end,
            has_metadata=function() return false end,is_protected=function() return false end},
        write=function(p,node) if p.x==0 then fails=fails+1; error('boom') end writes[#writes+1]=p.x..':'..p.y end}
    local n=build.clear_trunks(plan,ops)
    assert(fails==1 and n==8 and #writes==8 and writes[1]=='3:4')
end
