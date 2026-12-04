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
