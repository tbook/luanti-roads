-- SPDX-License-Identifier: GPL-3.0-or-later
local surface=dofile('src/surface.lua')
local raster=dofile('src/raster.lua')
local edges=dofile('src/edges.lua')
local planner=dofile('src/planner.lua')
local plans=dofile('src/plans.lua')
local build=dofile('src/build.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster,edges))
local bounds={min_x=-4,max_x=12,min_y=-4,max_y=8,min_z=-4,max_z=4}
local changed,meta,protected=false,false,false
local access={
    get_node=function(p)
        if p.x==2 and p.y>=1 and p.y<=4 then
            return {name=(changed=='name' and p.y==1) and 'mcl_core:wood' or
                (p.y==3 and 'mcl_core:leaves' or 'mcl_core:tree'),
                param2=(changed=='orientation' and p.y==1) and 2 or 1}
        end
        return {name=p.y<=0 and 'mcl_core:dirt' or 'air',param2=0}
    end,
    has_metadata=function(p) return meta and p.x==2 and p.y==1 end,
    is_protected=function(p) return protected and p.x==2 and p.y==1 end,
    get_natural_light=function() return 15 end,
}
local terrain=assert(surface.inspect(bounds,'alice',access))
local a,b={x=0,y=0,z=0},{x=4,y=0,z=0}
local function ep(p) return {requested={x=p.x,y=.5,z=p.z},ground=p,resolved=p} end
local request={start=a,goal=b,provenance={start=ep(a),goal=ep(b)}}
local search=assert(planner.new(terrain,request))
local result repeat result=search:step({max_expansions=1000}) until result.status~='running'
assert(result.status=='succeeded')
local plan=assert(plans.compose(terrain,result.route,{road_material='mcl_core:cobble'}))
local found={}
for _,p in ipairs(plan.expectations) do
    if p.x==2 and p.z==0 and p.y>=1 then found[p.y]=p end
end
assert(found[1].material=='mcl_core:tree' and found[1].node_param2==1)
assert(found[3].material=='mcl_core:leaves' and not found[4])
local function execute()
    local queue,writes={},{}
    local status,metrics
    assert(build.new(plan,{access=access,classify=surface.classify,has_timer=function() return false end,
        now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,load=function() end,
        write=function(p,n) writes[#writes+1]={x=p.x,y=p.y,z=p.z,name=n.name} end},
        function(e,m) status=e or 'success'; metrics=m end))
    while #queue>0 do table.remove(queue,1)() end
    return status,metrics,writes
end
local status,metrics,writes=execute()
assert(status=='success' and #writes==plan.metrics.write_count and metrics.writes==#writes)
local cleared=0
for _,p in ipairs(writes) do
    if p.x==2 and p.z==0 and p.y>0 then assert(p.y<=3 and p.name=='air'); cleared=cleared+1 end
end
assert(cleared==3)
for _,case in ipairs({'name','orientation','metadata','protection'}) do
    changed=case=='name' and 'name' or case=='orientation' and 'orientation' or false
    meta=case=='metadata'; protected=case=='protection'
    local error,_,performed=execute()
    assert(error.code=='stale_plan' and #performed==0,case)
end
changed='name'; meta=false; protected=false
local blocked=assert(surface.inspect(bounds,'alice',access))
assert(blocked.get_column(2,0).status=='structure')
local blocked_search=assert(planner.new(blocked,request))
repeat result=blocked_search:step({max_expansions=1000}) until result.status~='running'
assert(result.status=='failed')
for _,name in ipairs({'mcl_core:tree','mcl_core:tree_bark','mcl_core:stripped_oak',
    'mcl_mangrove:mangrove_tree','mcl_mangrove:mangrove_tree_bark',
    'mcl_mangrove:mangrove_stripped','mcl_mangrove:mangrove_stripped_bark',
    'mcl_mangrove:mangroveleaves','mcl_mangrove:mangroveleaves_orphan','mcl_core:leaves_orphan'}) do
    assert(surface.classify({name=name,param2=3},false).node_param2==3,name)
    assert(surface.classify({name=name},true).kind=='obstacle',name)
end
assert(surface.classify({name='mcl_core:wood'},false).kind=='obstacle')
print('ok - bounded forest road and stale tree checks')

-- Mangrove roots (issue 247). Column x=2 carries headroom blocks at y=1..3 over
-- ground at y=0; the route runs x=0..4 along z=0.
local function root_route(ground_name,above_name)
    local rb={min_x=-4,max_x=12,min_y=-4,max_y=8,min_z=-4,max_z=4}
    local rAccess={
        get_node=function(p)
            if p.y==0 then return {name=ground_name,param2=0} end
            if p.y<0 then return {name='mcl_core:dirt',param2=0} end
            if p.x==2 and p.y>=1 and p.y<=3 and above_name then return {name=above_name,param2=0} end
            return {name='air',param2=0}
        end,
        has_metadata=function() return false end,
        is_protected=function() return false end,
        get_natural_light=function() return 15 end,
    }
    local rterrain=assert(surface.inspect(rb,'alice',rAccess))
    local ra,rbp={x=0,y=0,z=0},{x=4,y=0,z=0}
    local rrequest={start=ra,goal=rbp,provenance={start=ep(ra),goal=ep(rbp)}}
    local rsearch=assert(planner.new(rterrain,rrequest))
    local rres repeat rres=rsearch:step({max_expansions=1000}) until rres.status~='running'
    if rres.status~='succeeded' then return 'failed' end
    local rplan=assert(plans.compose(rterrain,rres.route,{road_material='mcl_core:cobble'}))
    local queue,writes={},{}
    local status=nil
    assert(build.new(rplan,{access=rAccess,classify=surface.classify,has_timer=function() return false end,
        now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,load=function() end,
        write=function(p,n) writes[#writes+1]={x=p.x,y=p.y,z=p.z,name=n.name} end},
        function(e) status=e or 'success' end))
    while #queue>0 do table.remove(queue,1)() end
    return status,rplan,writes
end
-- Plain roots over dirt: the route succeeds, and the roots are cleared from the
-- road column's headroom.
do
    local status,plan,writes=root_route('mcl_core:dirt_with_grass','mcl_mangrove:mangrove_roots')
    assert(status=='success','plain roots: '..tostring(status))
    local found={}
    for _,p in ipairs(plan.expectations) do
        if p.x==2 and p.z==0 and p.y>=1 then found[p.y]=p end
    end
    assert(found[1].material=='mcl_mangrove:mangrove_roots' and found[3].material=='mcl_mangrove:mangrove_roots')
    local cleared=0
    for _,p in ipairs(writes) do
        if p.x==2 and p.z==0 and p.y>0 then assert(p.y<=3 and p.name=='air'); cleared=cleared+1 end
    end
    assert(cleared==3,'plain roots cleared: '..cleared)
end
-- Muddy roots as ground: the route builds exactly as it does over mud.
do
    local mud_status,mud_plan,mud_writes=root_route('mcl_mud:mud',nil)
    local root_status,root_plan,root_writes=root_route('mcl_mangrove:mangrove_mud_roots',nil)
    assert(mud_status=='success' and root_status=='success',tostring(mud_status)..' '..tostring(root_status))
    assert(#mud_writes==#root_writes and #mud_plan.expectations==#root_plan.expectations)
    for i,w in ipairs(root_writes) do
        local m=mud_writes[i]
        assert(m.x==w.x and m.y==w.y and m.z==w.z and m.name==w.name:gsub('mcl_mangrove:mangrove_mud_roots','mcl_mud:mud'),'write '..i)
    end
end
-- Waterlogged roots and existing obstacles in headroom still block the route.
for _,above in ipairs({'mcl_mangrove:water_logged_roots','mcl_mangrove:river_water_logged_roots','mcl_core:wood'}) do
    assert(root_route('mcl_core:dirt_with_grass',above)=='failed',above)
end
print('ok - mangrove roots route as trunks and mud, waterlogged roots and obstacles still block')

-- Bamboo stalks and hanging propagules (issue 256). Column x=2 holds the given
-- nodes over dirt-with-grass at y=0; the route runs x=0..4 along z=0. The build
-- runs with trunks=surface.trunk_nodes against an access that reflects its writes.
local function column_route(column,protected)
    -- The window tops out above the stalks: a column whose top node is not air is unknown.
    local window={min_x=-4,max_x=12,min_y=-4,max_y=14,min_z=-4,max_z=4}
    local world={}
    local function key(p) return p.x..':'..p.y..':'..p.z end
    for y,name in pairs(column) do world['2:'..y..':0']=name end
    local function node(p)
        local name=world[key(p)]
        if name then return {name=name,param2=0} end
        if p.y==0 then return {name='mcl_core:dirt_with_grass',param2=0} end
        if p.y<0 then return {name='mcl_core:dirt',param2=0} end
        return {name='air',param2=0}
    end
    local access={
        get_node=node,
        has_metadata=function() return false end,
        is_protected=function(p) return (protected or {})[key(p)] or false end,
        get_natural_light=function() return 15 end,
    }
    local rterrain=assert(surface.inspect(window,'alice',access))
    local ra,rbp={x=0,y=0,z=0},{x=4,y=0,z=0}
    local rrequest={start=ra,goal=rbp,provenance={start=ep(ra),goal=ep(rbp)}}
    local rsearch=assert(planner.new(rterrain,rrequest))
    local rres repeat rres=rsearch:step({max_expansions=1000}) until rres.status~='running'
    if rres.status~='succeeded' then return 'failed' end
    local rplan=assert(plans.compose(rterrain,rres.route,{road_material='mcl_core:cobble'}))
    local queue,writes={},{}
    local status=nil
    assert(build.new(rplan,{access=access,classify=surface.classify,trunks=surface.trunk_nodes,
        has_timer=function() return false end,now=function() return 0 end,
        after=function(_,fn) queue[#queue+1]=fn end,load=function() end,
        write=function(p,n) world[key(p)]=n.name; writes[#writes+1]={x=p.x,y=p.y,z=p.z,name=n.name} end},
        function(e) status=e or 'success' end))
    while #queue>0 do table.remove(queue,1)() end
    return status,rplan,world,writes
end
-- An 11-tall stalk (bamboo_1..3 and an endcap among the names) across the road
-- column: the planned headroom is cleared, and the rest of the stalk above it
-- goes too, leaving no bamboo in the column.
do
    local column={[1]='mcl_bamboo:bamboo',[2]='mcl_bamboo:bamboo_1',[3]='mcl_bamboo:bamboo_2',
        [4]='mcl_bamboo:bamboo_3',[11]='mcl_bamboo:bamboo_endcap'}
    for y=5,10 do column[y]='mcl_bamboo:bamboo' end
    local status,plan,world,writes=column_route(column)
    assert(status=='success','stalk: '..tostring(status))
    local found={}
    for _,p in ipairs(plan.expectations) do
        if p.x==2 and p.z==0 and p.y>=1 then found[p.y]=p end
    end
    assert(found[1].kind=='replaceable' and found[1].material=='mcl_bamboo:bamboo' and found[1].node_param2==0)
    assert(found[3].material=='mcl_bamboo:bamboo_2')
    for y=1,11 do assert(world['2:'..y..':0']=='air','stalk left at y='..y) end
    local cleared=0
    for _,p in ipairs(writes) do
        if p.x==2 and p.z==0 and p.y>0 then assert(p.name=='air'); cleared=cleared+1 end
    end
    assert(cleared==11,'stalk cleared: '..cleared)
end
-- A stalk above the road and its headroom is cleared only up to a protected
-- node, which stays; the cut below it is not forced.
do
    local column={}
    for y=1,11 do column[y]='mcl_bamboo:bamboo' end
    local status,_,world=column_route(column,{['2:6:0']=true})
    assert(status=='success','protected stalk: '..tostring(status))
    for y=1,5 do assert(world['2:'..y..':0']=='air','cleared to 5 at y='..y) end
    for y=6,11 do assert(world['2:'..y..':0']=='mcl_bamboo:bamboo','protected stalk kept at y='..y) end
end
-- Protected bamboo in the headroom blocks the route.
assert(column_route({[2]='mcl_bamboo:bamboo'},{['2:2:0']=true})=='failed')
-- Crafted bamboo blocks in the headroom still block the route.
for _,name in ipairs({'mcl_bamboo:bamboo_block','mcl_bamboo:bamboo_plank'}) do
    assert(column_route({[1]=name,[2]=name,[3]=name})=='failed',name)
end
-- Hanging propagules are cleared from the headroom like other small plants.
do
    local status,plan,world,writes=column_route({[1]='mcl_mangrove:hanging_propagule_1',
        [2]='mcl_mangrove:hanging_propagule_1',[3]='mcl_mangrove:hanging_propagule_1'})
    assert(status=='success','propagules: '..tostring(status))
    local found=0
    for _,p in ipairs(plan.expectations) do
        if p.x==2 and p.z==0 and p.y>=1 and p.y<=3 then
            assert(p.kind=='replaceable' and p.material=='mcl_mangrove:hanging_propagule_1'); found=found+1
        end
    end
    assert(found==3)
    for y=1,3 do assert(world['2:'..y..':0']=='air') end
end
print('ok - bamboo stalks clear with their cut, protected and crafted bamboo block, propagules clear')
