-- SPDX-License-Identifier: GPL-3.0-or-later
-- Real planner/composer/builder exercise for each cardinal landing.
local raster=dofile('src/raster.lua')
local edges=dofile('src/edges.lua')
local planner=dofile('src/planner.lua')
local plans=dofile('src/plans.lua')
local build=dofile('src/build.lua')
local seam=dofile('src/seam.lua')
local surface=dofile('src/surface.lua')
local dock=dofile('src/dock_geometry.lua')
local fixture=dofile('tests/terrain.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster,edges))
planner.set_seam_dependencies(seam,raster); plans.set_seam_dependency(seam)
build.set_seam_dependencies(seam,raster); build.set_dock_dependency(dock)
local function key(p) return p.x..':'..p.y..':'..p.z end
for _,d in ipairs({{1,0,0},{0,1,2},{-1,0,4},{0,-1,6}}) do
    local dx,dz,h=d[1],d[2],d[3]
    local function point(along,y,side)
        local x,z=along*dx-(side or 0)*dz,along*dz+(side or 0)*dx
        return {x=x==0 and 0 or x,y=y,z=z==0 and 0 or z}
    end
    local a,b,c=point(-8,0),point(-4,0),point(0,0)
    local surfaces=assert(raster.join(assert(raster.segment(a,b)),assert(raster.segment(b,c)))).columns
    local source={centerline={a,b,c},headings={h,h},expectations={},writes={}}
    local snapshot={}
    for _,p in ipairs(surfaces) do for y=-1,3 do
        source.expectations[#source.expectations+1]={x=p.x,y=y,z=p.z,kind=y<=0 and 'natural' or 'air',
            material=y<=0 and 'mcl_core:stone' or nil,protected=false}
        snapshot[#snapshot+1]={x=p.x,y=y,z=p.z,name=y<=0 and 'mcl_core:stone' or 'air',param2=0,
            has_metadata=false,protected=false,has_timer=false}
        if y==0 then source.writes[#source.writes+1]={x=p.x,y=y,z=p.z,kind='road'} end
    end end
    local patch,patch_error=seam.derive(raster,source,surfaces,snapshot,surface.classify)
    assert(patch,patch_error and patch_error.reason)
    local terrain=fixture.rectangle(-24,24,-24,24,0); terrain.owner='alice'
    terrain.bounds.min_y=-16; terrain.bounds.max_y=15
    for _,col in pairs(terrain.columns) do
        col.material='mcl_core:stone'
        for _,entry in pairs(col.band) do if entry.kind=='natural' then entry.material='mcl_core:stone' end end
    end
    local nodes={}
    for _,p in ipairs(patch.preserved) do nodes[key(p)]={name=p.name,param2=p.param2} end
    for _,p in ipairs(patch.surfaces) do terrain:set_node(p.x,p.z,p.y,{kind='natural',material='mcl_core:cobble',protected=false}) end
    local landing=point(8,1)
    local candidate={version=1,material='mcl_core:wood',width=3,water_y=0,deck_y=1,
        first_water_row=1,length=11,landing=landing,direction={x=dx,z=dz},arrival_heading=h,observations={}}
    for row=0,14 do for side=-4,4 do if row>0 or math.abs(side)<=1 then
        for y=-16,15 do
            local p=point(8+row,y,side)
            local name=y<0 and 'mcl_core:stone' or y==0 and (row==0 and 'mcl_core:stone' or 'mcl_core:water_source') or 'air'
            local cls=surface.classify({name=name,param2=0},false)
            p.name,p.param2,p.kind,p.material=name,0,cls.kind,cls.material
            p.has_metadata,p.has_timer,p.protected=false,false,false
            candidate.observations[#candidate.observations+1]=p
            nodes[key(p)]={name=name,param2=0}
        end
        if row>0 then local p=point(8+row,0,side); terrain.columns[p.x..':'..p.z].status='water' end
    end end end
    local access={get_node=function(p) return nodes[key(p)] or {name=p.y<=0 and 'mcl_core:stone' or 'air',param2=0} end,
        has_metadata=function() return false end,is_protected=function() return false end,
        get_natural_light=function() return 15 end}
    local timer=function() return false end
    local ground=point(8,0)
    local req={start=c,goal=landing,start_heading=h,start_seam=patch,terminal_dock=candidate,provenance={
        start={origin='growth_seam',requested=point(0,0.5),ground=c,resolved=c},
        goal={requested=point(8,0.5),ground=ground,resolved=landing}}}
    local config={road_material='mcl_core:cobble',seam_access=access,seam_has_timer=timer,
        dock_geometry=dock,dock_classify=surface.classify}
    local search,err=planner.new(terrain,req,config); assert(search,err and err.reason)
    local result=search:step({max_expansions=1000})
    while result.status=='running' do result=search:step({max_expansions=1000}) end
    assert(result.status=='succeeded',result.error and result.error.reason)
    local plan,why=plans.compose(terrain,result.route,config); assert(plan,why and why.reason)
    assert(plan.version==4)
    local queue,writes,outcome={}, {},nil
    local job,build_error=build.new(plan,{after=function(_,f) queue[#queue+1]=f end,load=function() end,
        now=function() return 0 end,access=access,has_timer=timer,classify=surface.classify,
        write=function(p,n) writes[key(p)]=n; nodes[key(p)]=n end},function(e) outcome=e or 'ok' end)
    assert(job,build_error and build_error.reason)
    while #queue>0 do table.remove(queue,1)() end
    assert(outcome=='ok',type(outcome)=='table' and outcome.reason or tostring(outcome))
    for row=0,10 do for side=-1,1 do
        local p=point(8+row,1,side); assert(writes[key(p)] and writes[key(p)].name=='mcl_core:wood')
    end end
    for _,p in ipairs(patch.preserved) do assert(not writes[key(p)],'source seam must remain preserved') end
end
print('ok - real dock planning, composition, and builder in all cardinal orientations')
