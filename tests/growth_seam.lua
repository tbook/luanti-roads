-- SPDX-License-Identifier: GPL-3.0-or-later
local raster=dofile('src/raster.lua')
local seam=dofile('src/seam.lua')
local source_classify=dofile('src/surface.lua').classify
local edges=dofile('src/edges.lua')
local planner=dofile('src/planner.lua')
local plans=dofile('src/plans.lua')
local build=dofile('src/build.lua')
local classify=dofile('src/surface.lua').classify
local fixture=dofile('tests/terrain.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster,edges))
planner.set_seam_dependencies(seam,raster); plans.set_seam_dependency(seam); build.set_seam_dependencies(seam,raster)
local a,b,c={x=0,y=0,z=0},{x=4,y=0,z=0},{x=8,y=0,z=0}
local surfaces=assert(raster.join(assert(raster.segment(a,b)),assert(raster.segment(b,c)))).columns
local source={centerline={a,b,c},headings={0,0},expectations={},writes={}}
local snapshot={}
for _,p in ipairs(surfaces) do
    for y=-1,3 do
        source.expectations[#source.expectations+1]={x=p.x,y=y,z=p.z,kind=y<=0 and 'natural' or 'air',material=y<=0 and 'mcl_core:stone' or nil,protected=false}
        snapshot[#snapshot+1]={x=p.x,y=y,z=p.z,name=y<=0 and 'mcl_core:stone' or 'air',
            param2=0,has_metadata=false,protected=false,has_timer=false}
        if y==0 then source.writes[#source.writes+1]={x=p.x,y=y,z=p.z,kind='road'} end
    end
end
local patch=assert(seam.derive(raster,source,surfaces,snapshot,source_classify))
local terrain=fixture.rectangle(-4,30,-5,8,0); terrain.owner='alice'
for _,col in pairs(terrain.columns) do
    col.material='mcl_core:stone'
    for _,entry in pairs(col.band) do if entry.kind=='natural' then entry.material='mcl_core:stone' end end
end
local path_column=terrain:set_column(10,0,-2)
path_column.material='mcl_core:grass_path'; path_column.fill_material='mcl_core:dirt'
path_column.band[0].material='mcl_core:grass_path'
path_column.band[-1].material='mcl_core:dirt'; path_column.band[-2].material='mcl_core:dirt'
local fern_column=terrain:set_column(12,1,2)
fern_column.material='mcl_core:stone'
for _,entry in pairs(fern_column.band) do if entry.kind=='natural' then entry.material='mcl_core:stone' end end
terrain:set_node(12,1,3,{kind='replaceable',material='mcl_flowers:double_fern',protected=false})
terrain:set_node(12,1,4,{kind='replaceable',material='mcl_flowers:double_fern_top',protected=false})
local raw={}
local function key(p) return p.x..':'..p.y..':'..p.z end
for _,p in ipairs(patch.preserved) do raw[key(p)]={name=p.name,param2=p.param2} end
for _,p in ipairs(patch.surfaces) do terrain:set_node(p.x,p.z,p.y,{kind='natural',material='mcl_core:cobble',protected=false}) end
local access={get_node=function(p)
    if p.x==12 and p.z==1 then
        if p.y==3 then return {name='mcl_flowers:double_fern',param2=0} end
        if p.y==4 then return {name='mcl_flowers:double_fern_top',param2=0} end
        return {name=p.y<=2 and 'mcl_core:stone' or 'air',param2=0}
    end
    if p.x==10 and p.z==0 and p.y==-2 then return {name='mcl_core:grass_path',param2=0} end
    if p.x==10 and p.z==0 and p.y==-1 then return {name='air',param2=0} end
    if p.x==10 and p.z==0 and p.y==0 then return {name='air',param2=0} end
    return raw[key(p)] or {name=p.y<=0 and 'mcl_core:stone' or 'air',param2=0}
end,
    has_metadata=function() return false end,is_protected=function() return false end}
local function timer() return false end
local function request(old_ground)
    local goal={x=16,y=0,z=0}
    return {start=c,goal=goal,start_heading=0,start_seam=patch,provenance={
        start={origin='growth_seam',requested={x=8,y=old_ground+0.5,z=0},ground={x=8,y=old_ground,z=0},resolved=c},
        goal={requested={x=16,y=0.5,z=0},ground=goal,resolved=goal}}}
end
local config={road_material='mcl_core:cobble',seam_access=access,seam_has_timer=timer}
-- The terminal goal is a special growth endpoint: the deck may stand one
-- node above natural ground and its final road cap ends at the landing.
do
    local req=request(0)
    req.goal={x=16,y=1,z=0}
    req.provenance.goal={requested={x=16,y=0.5,z=0},ground={x=16,y=0,z=0},resolved=req.goal}
    req.terminal_dock={version=1,landing=req.goal,direction={x=1,z=0},arrival_heading=0,deck_y=1,water_y=0,
        width=3,length=11,first_water_row=1,material='mcl_core:wood',observations={}}
    for row=0,14 do for side=-4,4 do
        if row>0 or math.abs(side)<=1 then for y=-1,4 do
            local name=y<0 and 'mcl_core:stone' or y==0 and (row==0 and 'mcl_core:stone' or 'mcl_core:water_source') or 'air'
            local c=classify({name=name,param2=0},false)
            req.terminal_dock.observations[#req.terminal_dock.observations+1]={x=16+row,y=y,z=side,
                name=name,param2=0,kind=c.kind,material=c.material,protected=false,has_metadata=false,has_timer=false}
        end end
    end end
    terrain.bounds.min_y=-1; terrain.bounds.max_y=4
    local terminal_config={road_material=config.road_material,seam_access=access,seam_has_timer=timer,
        dock_geometry=dofile('src/dock_geometry.lua'),dock_classify=classify}
    for z=-1,1 do terrain.columns['17:'..z].status='water' end
    local search,err=planner.new(terrain,req,terminal_config)
    assert(search,err and err.reason)
    local result=search:step({max_expansions=1000})
    while result.status=='running' do result=search:step({max_expansions=1000}) end
    assert(result.status=='succeeded',result.error and result.error.reason)
    assert(result.route.centerline[#result.route.centerline].y==1)
    assert(result.route.headings[#result.route.headings]==0)
    local plan,why=plans.compose(terrain,result.route,terminal_config)
    assert(plan,why and why.reason)
    assert(plan.version==4 and plan.dock.geometry.material=='mcl_core:wood')
    build.set_dock_dependency(terminal_config.dock_geometry)
    local observed={}
    for _,p in ipairs(req.terminal_dock.observations) do observed[key(p)]={name=p.name,param2=p.param2} end
    local queue,writes,outcome={},0,nil
    local ops={after=function(_,f) queue[#queue+1]=f end,load=function() end,now=function() return 0 end,
        access={get_node=function(p) return observed[key(p)] or access.get_node(p) end,
            has_metadata=function() return false end,is_protected=function() return false end,
            get_natural_light=function() return 15 end},
        has_timer=timer,classify=classify,write=function() writes=writes+1 end}
    local job,build_error=build.new(plan,ops,function(err) outcome=err or 'ok' end)
    assert(job,build_error and build_error.reason)
    while #queue>0 do table.remove(queue,1)() end
    assert(outcome=='ok' and writes>0,type(outcome)=='table' and outcome.reason or tostring(outcome))
    local function clone(t)
        if type(t)~='table' then return t end
        local c={}; for k,v in pairs(t) do c[k]=clone(v) end; return c
    end
    for _,mutate in ipairs({
        function(p) p.dock.geometry.material='default:wood' end,
        function(p) p.request.terminal_dock.direction={x=0,z=1} end,
        function(p) p.headings[#p.headings]=2 end,
        function(p) for _,w in ipairs(p.writes) do if w.kind=='dock' then w.material='mcl_core:stone'; break end end end,
        function(p) for i,w in ipairs(p.writes) do if w.kind=='dock' then table.remove(p.writes,i); break end end end,
        function(p) local e=p.expectations[#p.expectations]; table.remove(p.expectations); assert(e) end,
        function(p) p.writes[#p.writes+1]={x=3,y=1,z=3,kind='dock',material='mcl_core:wood'} end,
    }) do
        local bad=clone(plan); mutate(bad)
        local invalid=build.new(bad,ops,function() end)
        assert(not invalid,'altered dock plan must fail before preflight')
    end
    local function stale(change)
        local q,n,finished={},0,nil
        local a={get_node=ops.access.get_node,has_metadata=ops.access.has_metadata,
            is_protected=ops.access.is_protected,get_natural_light=ops.access.get_natural_light}
        local test={after=function(_,f) q[#q+1]=f end,load=ops.load,now=ops.now,access=a,
            has_timer=timer,classify=classify,write=function() n=n+1 end}
        change(test)
        local start,err=build.new(plan,test,function(e) finished=e or 'ok' end)
        assert(start,err and err.reason)
        while #q>0 do table.remove(q,1)() end
        assert(type(finished)=='table' and n==0,'stale dock must fail before every write')
    end
    for _,change in ipairs({
        function(o) local get=o.access.get_node; o.access.get_node=function(p)
            if p.x==18 and p.y==0 and p.z==0 then return {name='mcl_core:water_flowing',param2=0} end
            return get(p) end end,
        function(o) local get=o.access.get_node; o.access.get_node=function(p)
            if p.x==16 and p.y==0 and p.z==0 then return {name='mcl_core:gravel',param2=0} end
            return get(p) end end,
        function(o) local get=o.access.get_node; o.access.get_node=function(p)
            if p.x==18 and p.y==2 and p.z==0 then return {name='mcl_core:stone',param2=0} end
            return get(p) end end,
        function(o) o.access.is_protected=function(p) return p.x==18 and p.y==0 and p.z==0 end end,
        function(o) o.access.has_metadata=function(p) return p.x==18 and p.y==0 and p.z==0 end end,
        function(o) o.has_timer=function(p) return p.x==18 and p.y==0 and p.z==0 end end,
        function(o) o.access.get_natural_light=function() return 0 end end,
    }) do stale(change) end
    req.terminal_dock.observations[1].has_timer=true
    assert(not planner.new(terrain,req,terminal_config))
    for z=-1,1 do terrain.columns['17:'..z].status='ok' end
end
local lastplan
for _,old_y in ipairs({-2,2}) do
    local search=assert(planner.new(terrain,request(old_y),config))
    local result=search:step({max_expansions=1000})
    while result.status=='running' do result=search:step({max_expansions=1000}) end
    assert(result.status=='succeeded',result.error and result.error.reason)
    assert(result.route.centerline[1].y==0 and result.route.headings[1]==0)
    local plan,why=plans.compose(terrain,result.route,config)
    assert(plan,why and why.reason)
    lastplan=plan
    assert(plan.version==3 and plan.seam_version==1)
    local fern_top_index
    for i,w in ipairs(plan.writes) do
        if w.x==12 and w.y==4 and w.z==1 then fern_top_index=i; assert(w.kind=='air') end
    end
    assert(fern_top_index,'growth must clear the fern top beyond normal headroom')
    local top_write=table.remove(plan.writes,fern_top_index)
    local missing,missing_err=build.new(plan,{classify=classify},function() end)
    assert(not missing and missing_err.code=='build_failed')
    table.insert(plan.writes,fern_top_index,top_write)
    local top_expectation
    for _,e in ipairs(plan.expectations) do if e.x==12 and e.y==4 and e.z==1 then top_expectation=e end end
    assert(top_expectation)
    top_expectation.material='mcl_flowers:fern'
    local invalid,invalid_err=build.new(plan,{classify=classify},function() end)
    assert(not invalid and invalid_err.code=='build_failed')
    top_expectation.material='mcl_flowers:double_fern_top'
    local path_fill
    for _,write in ipairs(plan.writes) do
        if write.x==10 and write.y==-1 and write.z==0 then path_fill=write; break end
    end
    assert(path_fill and path_fill.kind=='fill' and path_fill.material=='mcl_core:dirt',
        'raised growth road did not use full dirt fill over grass path')
    local path_expectation
    for _,expectation in ipairs(plan.expectations) do
        if expectation.x==10 and expectation.y==-2 and expectation.z==0 then path_expectation=expectation; break end
    end
    assert(path_expectation and path_expectation.material=='mcl_core:grass_path',
        'growth plan lost the surveyed grass-path expectation')
    local queue,writes={},0
    local ops={after=function(_,f) queue[#queue+1]=f end,load=function() end,now=function() return 0 end,
        access=access,has_timer=timer,classify=classify,write=function() writes=writes+1 end}
    local outcome
    assert(build.new(plan,ops,function(err) outcome=err or 'ok' end))
    while #queue>0 do table.remove(queue,1)() end
    assert(outcome=='ok' and writes>0, type(outcome)=='table' and outcome.reason or tostring(outcome))
    local p=patch.preserved[1]
    plan.writes[#plan.writes+1]={x=p.x,y=p.y,z=p.z,kind='air'}
    local job,err=build.new(plan,ops,function() end)
    assert(not job and err.code=='build_failed')
    table.remove(plan.writes)
end
local original=access.has_metadata
access.has_metadata=function() return true end
local bad,err=planner.new(terrain,request(0),config)
assert(not bad and err.code=='seam_changed')
access.has_metadata=original
local function attempt(change)
    local queue,writes,outcome={},0
    local ops={after=function(_,f) queue[#queue+1]=f end,load=function() end,now=function() return 0 end,
        access={get_node=access.get_node,has_metadata=access.has_metadata,is_protected=access.is_protected},
        has_timer=timer,classify=classify,write=function() writes=writes+1 end}
    change(ops)
    local job,err=build.new(lastplan,ops,function(e) outcome=e or 'ok' end)
    if not job then return err,writes end
    while #queue>0 do table.remove(queue,1)() end
    return outcome,writes
end
-- A saved grass support may decay only under its preserved cobble. Exercise
-- both a survey already seeing dirt and decay after composition/preflight setup.
local support
for _,p in ipairs(patch.preserved) do
    if p.x==8 and p.y==-1 and p.z==0 then support=p end
end
assert(support)
support.name='mcl_core:dirt_with_grass'; support.param2=28
raw[key(support)]={name=support.name,param2=support.param2}
terrain.get_column(8,0).band[-1].material=support.name
local search=assert(planner.new(terrain,request(0),config))
local result=search:step({max_expansions=1000})
while result.status=='running' do result=search:step({max_expansions=1000}) end
assert(result.status=='succeeded')
local undecayed=assert(plans.compose(terrain,result.route,config))
raw[key(support)]={name='mcl_core:dirt',param2=0}
-- A previously captured survey still reports grass.
assert(seam.check_request(raster,request(0),terrain,access,timer))
terrain.get_column(8,0).band[-1].material='mcl_core:dirt'
local queue,outcome={},nil
local ops={after=function(_,f) queue[#queue+1]=f end,load=function() end,now=function() return 0 end,
    access=access,has_timer=timer,classify=classify,write=function() end}
assert(build.new(undecayed,ops,function(e) outcome=e or 'ok' end))
while #queue>0 do table.remove(queue,1)() end
assert(outcome=='ok',type(outcome)=='table' and outcome.reason or tostring(outcome))
search=assert(planner.new(terrain,request(0),config))
result=search:step({max_expansions=1000})
while result.status=='running' do result=search:step({max_expansions=1000}) end
assert(result.status=='succeeded')
local decayed,why=plans.compose(terrain,result.route,config)
assert(decayed,why and why.reason)
local footprint={}
for i=1,#decayed.centerline-1 do
    for _,p in ipairs(assert(raster.segment(decayed.centerline[i],decayed.centerline[i+1])).columns) do
        footprint[p.x..':'..p.z]=p
    end
end
local columns={}; for _,p in pairs(footprint) do columns[#columns+1]=p end
local snap={}
for _,p in ipairs(decayed.expectations) do
    local n=access.get_node(p)
    snap[#snap+1]={x=p.x,y=p.y,z=p.z,name=n.name,param2=n.param2,
        has_metadata=false,protected=false,has_timer=false}
end
local next_patch,derive_error=seam.derive(raster,decayed,columns,snap,classify)
assert(next_patch,derive_error and derive_error.reason)
assert(support.name=='mcl_core:dirt_with_grass' and support.param2==28)
local carried=false
for _,p in ipairs(next_patch.preserved) do
    if key(p)==key(support) then
        assert(p.name==support.name and p.param2==28); carried=true
    end
end
assert(carried,'the next seam must retain the original expectation')
local index=seam.preserved_index(patch.preserved)
assert(not seam.matches_node(support,{name='mcl_core:dirt',param2=0},{}))
local above=index['8:0:0']; local old_above=above.name
above.name='mcl_core:stone'
assert(not seam.matches_node(support,{name='mcl_core:dirt',param2=0},index))
above.name=old_above
local original_meta=access.has_metadata
access.has_metadata=function(p) return key(p)==key(support) end
assert(not seam.check_patch(patch.preserved,access,'alice',timer))
access.has_metadata=original_meta
local original_protection=access.is_protected
access.is_protected=function(p) return key(p)==key(support) end
assert(not seam.check_patch(patch.preserved,access,'alice',timer))
access.is_protected=original_protection
assert(not seam.check_patch(patch.preserved,access,'alice',function(p) return key(p)==key(support) end))
raw[key(support)]={name='mcl_core:dirt',param2=1}
assert(not seam.check_patch(patch.preserved,access,'alice',timer))
raw[key(support)]={name='mcl_core:stone',param2=0}
assert(not seam.check_patch(patch.preserved,access,'alice',timer))
support.name='mcl_core:stone'; support.param2=0
raw[key(support)]={name=support.name,param2=0}
terrain.get_column(8,0).band[-1].material=support.name
for i,change in ipairs({
    function(o) o.access.has_metadata=function() return true end end,
    function(o) o.access.is_protected=function() return true end end,
    function(o) o.has_timer=function() return nil end end,
    function(o) local get=o.access.get_node; o.access.get_node=function(p)
        if p.x==8 and p.y==-1 and p.z==0 then return nil end
        return get(p)
    end end,
    function(o) local get=o.access.get_node; o.access.get_node=function(p)
        if p.x==8 and p.y==1 and p.z==0 then return {name='mcl_core:stone',param2=0} end
        return get(p)
    end end,
    function(o) local get=o.access.get_node; o.access.get_node=function(p)
        if p.x==10 and p.y==-1 and p.z==0 then return {name='mcl_core:stone',param2=0} end
        return get(p)
    end end,
    function(o) local protect=o.access.is_protected; o.access.is_protected=function(p,owner)
        return p.x==10 and p.y==-1 and p.z==0 or protect(p,owner)
    end end,
}) do
    local e,writes=attempt(change)
    assert((e.code=='seam_changed' or e.code=='stale_plan') and writes==0,
        i..':'..tostring(e.code)..':'..tostring(e.reason)..':'..writes)
end
local removed=table.remove(lastplan.expectations,1)
local job,e=build.new(lastplan,{classify=classify},function() end)
assert(not job and e.code=='build_failed')
lastplan.expectations[#lastplan.expectations+1]=removed
local missing_write=table.remove(lastplan.writes,1)
job,e=build.new(lastplan,{classify=classify},function() end)
assert(not job and e.code=='build_failed')
lastplan.writes[#lastplan.writes+1]=missing_write
-- Shaped road writes are accepted on a v3 interior road and rejected when invalid.
assert(not lastplan.endpoints.goal.connector, 'fixture must have no arrival transition')
local road
for _,w in ipairs(lastplan.writes) do if w.kind=='road' then road=w; break end end
assert(road)
road.name='mcl_stairs:stair_cobble'; road.param2=1
job,e=build.new(lastplan,{classify=classify,after=function() end},function() end)
assert(job and not e, e and e.reason)
road.param2=4
job,e=build.new(lastplan,{classify=classify,after=function() end},function() end)
assert(not job and e.code=='build_failed')
road.name=nil; road.param2=nil
print('ok - growth seam planner, composition, and builder')

-- Version 3 seam roads: an exact preserved seam node may be an allowlisted shaped
-- road. Other names, and stair param2 above 3, are rejected before any write.
do
    local function clone(t)
        if type(t)~='table' then return t end
        local r={}
        for k,v in pairs(t) do r[k]=clone(v) end
        return r
    end
    local function seam_road(name,param2)
        local plan=clone(lastplan)
        local node
        for _,q in ipairs(plan.request.start_seam.preserved) do
            if q.x==8 and q.y==0 and q.z==0 then node=q end
        end
        assert(node and node.name=='mcl_core:cobble')
        local expectation
        for _,x in ipairs(plan.expectations) do
            if x.x==8 and x.y==0 and x.z==0 then expectation=x end
        end
        assert(expectation and expectation.name=='mcl_core:cobble')
        node.name=name; node.param2=param2
        expectation.name=name; expectation.param2=param2
        local queue,writes={},0
        local ops={after=function(_,f) queue[#queue+1]=f end,load=function() end,now=function() return 0 end,
            access={get_node=function(pos)
                if pos.x==8 and pos.y==0 and pos.z==0 then return {name=name,param2=param2} end
                return access.get_node(pos)
            end,has_metadata=access.has_metadata,is_protected=access.is_protected},
            has_timer=timer,classify=classify,write=function() writes=writes+1 end}
        local outcome
        local job,err=build.new(plan,ops,function(e) outcome=e or 'ok' end)
        if not job then return err.code,writes end
        while #queue>0 do table.remove(queue,1)() end
        return outcome,writes
    end
    for _,case in ipairs({{'mcl_core:cobble',0},{'mcl_stairs:slab_cobble',0},
        {'mcl_stairs:stair_cobble',0},{'mcl_stairs:stair_cobble',3}}) do
        local outcome,writes=seam_road(case[1],case[2])
        assert(outcome=='ok' and writes>0, case[1]..' '..tostring(outcome))
    end
    for _,case in ipairs({{'mcl_stairs:stair_cobble',4},{'mcl_stairs:stair_cobble',-1},
        {'mcl_stairs:slab_cobble_top',0},{'mcl_stairs:stair_cobble_top',0},{'mcl_core:stone',0}}) do
        local code,writes=seam_road(case[1],case[2])
        assert(code=='build_failed' and writes==0, case[1]..' '..tostring(case[2]))
    end
end
print('ok - version 3 shaped seam road acceptance and rejection')

-- T5: a growth seam whose surface nodes are exact slabs is fixed in the layout.
-- The seam columns are never rewritten and the new columns shape to fit them.
do
    local seam_xz={}
    for _,p in ipairs(patch.surfaces) do seam_xz[p.x..':'..p.z]=true end
    for _,p in ipairs(patch.preserved) do
        if p.y==0 and seam_xz[p.x..':'..p.z] then
            p.name='mcl_stairs:slab_cobble'; p.param2=0
            raw[key(p)]={name=p.name,param2=p.param2}
        end
    end
    for _,p in ipairs(patch.surfaces) do
        terrain:set_node(p.x,p.z,p.y,{kind='obstacle',material='mcl_stairs:slab_cobble',protected=false})
    end
    seam.set_classify(classify)
    local materials=dofile('src/road_materials.lua')
    local road_shapes=dofile('src/road_shapes.lua')
    plans.set_shapes_dependency(road_shapes)
    local plan_config={road_material='mcl_core:cobble',seam_access=access,seam_has_timer=timer}
    local function grow(goal_y)
        local req=request(0); req.goal={x=16,y=goal_y,z=0}
        req.provenance.goal={requested={x=16,y=goal_y+0.5,z=0},ground=req.goal,resolved=req.goal}
        local s,e=planner.new(terrain,req,plan_config)
        assert(s,e and e.reason)
        local r=s:step({max_expansions=1000})
        while r.status=='running' do r=s:step({max_expansions=1000}) end
        assert(r.status=='succeeded',r.error and r.error.reason)
        return plans.compose(terrain,r.route,plan_config)
    end
    local plan,err=grow(0)
    assert(plan,err and err.reason)
    local shaped=0
    for _,w in ipairs(plan.writes) do
        assert(not seam_xz[w.x..':'..w.z],'seam column must not be written')
        if w.name then
            -- A worn full road block (road_materials WEAR) is named but not shaped.
            if materials.is_road_full(w.name) then assert(w.param2==0)
            else
                assert(w.name=='mcl_stairs:slab_cobble' or w.name=='mcl_stairs:stair_cobble')
                shaped=shaped+1
            end
        end
    end
    -- The plan builds: the exact slab seam is accepted as already in place.
    local q,outcome={},nil
    local ops={after=function(_,f) q[#q+1]=f end,load=function() end,now=function() return 0 end,
        access=access,has_timer=timer,classify=classify,write=function() end}
    assert(build.new(plan,ops,function(e) outcome=e or 'ok' end))
    while #q>0 do table.remove(q,1)() end
    assert(outcome=='ok',type(outcome)=='table' and outcome.reason or tostring(outcome))
    -- Thin snow has settled in the clearance of a slab seam column (#161): the
    -- plan clears it with an air write and the exact seam still verifies and builds.
    do
        local s0={x=8,y=0,z=0}
        local above={x=s0.x,y=s0.y+1,z=s0.z}
        raw[key(above)]={name='mcl_core:snow',param2=0}
        terrain:set_node(above.x,above.z,above.y,{kind='replaceable',material='mcl_core:snow',protected=false})
        local snowy,serr=grow(0)
        assert(snowy,serr and serr.reason)
        local cleared
        for _,w in ipairs(snowy.writes) do if key(w)==key(above) then cleared=w end end
        assert(cleared and cleared.kind=='air','snow above a shaped seam must be cleared')
        local q2,outcome2={},nil
        local snow_ops={after=function(_,f) q2[#q2+1]=f end,load=function() end,now=function() return 0 end,
            access=access,has_timer=timer,classify=classify,write=function() end}
        assert(build.new(snowy,snow_ops,function(e) outcome2=e or 'ok' end))
        while #q2>0 do table.remove(q2,1)() end
        assert(outcome2=='ok',type(outcome2)=='table' and outcome2.reason or tostring(outcome2))
        raw[key(above)]={name='air',param2=0}
        terrain:set_node(above.x,above.z,above.y,{kind='air',protected=false})
    end
    for x=9,20 do for z=-5,8 do
        local c=terrain:set_column(x,z,math.floor((x-8)/4))
        c.material='mcl_core:stone'
        for _,e in pairs(c.band) do if e.kind=='natural' then e.material='mcl_core:stone' end end
    end end
    -- Shaped writes beside the seam: a flat extension leaves the seam alone.
    -- A rise right beside a fixed slab has no compatible shape; composing then
    -- fails rather than falling back to full blocks (a 1.5 node step).
    local rise,rerr=grow(2)
    assert(not rise and rerr.code=='composition_failed' and rerr.reason:find('fixed growth seam',1,true),
        rerr and rerr.reason)
    for x=9,20 do for z=-5,8 do
        local c=terrain:set_column(x,z,x>=13 and 1 or 0)
        c.material='mcl_core:stone'
        for _,e in pairs(c.band) do if e.kind=='natural' then e.material='mcl_core:stone' end end
    end end
    local far,ferr=grow(1)
    assert(far,ferr and ferr.reason)
    local named=0
    for _,w in ipairs(far.writes) do
        assert(not seam_xz[w.x..':'..w.z],'seam column must not be written')
        if w.name then named=named+1 end
    end
    assert(named>0,'columns beside the fixed seam must shape')
    -- Without usable shaping, full blocks could sit beside the slab seam: refuse.
    for _,cfg in ipairs({{shapes=false},{road_material='mcl_core:stone'}}) do
        local req=request(0); req.goal={x=16,y=1,z=0}
        req.provenance.goal={requested={x=16,y=1.5,z=0},ground=req.goal,resolved=req.goal}
        local c={seam_access=access,seam_has_timer=timer,road_material=cfg.road_material or 'mcl_core:cobble',shapes=cfg.shapes}
        local s=assert(planner.new(terrain,req,c))
        local r=s:step({max_expansions=1000})
        while r.status=='running' do r=s:step({max_expansions=1000}) end
        assert(r.status=='succeeded')
        local bad,berr=plans.compose(terrain,r.route,c)
        assert(not bad and berr.code=='composition_failed' and berr.reason:find('shaping is unavailable',1,true),
            berr and berr.reason)
    end
    print('ok - growth seam with fixed slab surfaces composes and builds')
end

-- T7: a diagonal seam whose nose reaches two nodes past its endpoint. The
-- recorded slabs sit on the diagonal sides; the nose column is a locked full
-- block. The route leaves cardinally one node lower just past the nose and
-- drops again later, so only the relaxed layout can compose the join.
do
    local P0, P1, E = {x=0,y=17,z=0}, {x=4,y=16,z=4}, {x=8,y=15,z=8}
    local slab_xyz = {['2:17:2']=true, ['3:17:1']=true, ['6:16:6']=true, ['7:16:5']=true}
    local source_surfaces = assert(raster.join(assert(raster.segment(P0,P1)), assert(raster.segment(P1,E)))).columns
    local src = {centerline={P0,P1,E}, headings={1,1}, expectations={}, writes={}}
    local snap = {}
    for _,p in ipairs(source_surfaces) do
        for y=p.y-1,p.y+3 do
            src.expectations[#src.expectations+1]={x=p.x,y=y,z=p.z,kind=y<=p.y and 'natural' or 'air',
                material=y<=p.y and 'mcl_core:stone' or nil,protected=false}
            snap[#snap+1]={x=p.x,y=y,z=p.z,name=y<=p.y and 'mcl_core:stone' or 'air',
                param2=0,has_metadata=false,protected=false,has_timer=false}
        end
        src.writes[#src.writes+1]={x=p.x,y=p.y,z=p.z,kind='road'}
    end
    local nose = seam.derive(raster, src, source_surfaces, snap, source_classify)
    assert(nose, 'diagonal seam must derive')
    local seam_at = {}
    for _,p in ipairs(nose.surfaces) do seam_at[p.x..':'..p.z] = p end
    local exact = {}
    for _,n in ipairs(nose.preserved) do
        local id = n.x..':'..n.y..':'..n.z
        if slab_xyz[(n.x-0)..':'..n.y..':'..n.z] then n.name='mcl_stairs:slab_cobble'; n.param2=0 end
        exact[id] = n
    end
    local terr = fixture.rectangle(-4,30,-5,20,0)
    terr.owner='alice'
    local function ground(x,z,y)
        local c = terr:set_column(x,z,y)
        c.material='mcl_core:stone'
        for _,e in pairs(c.band) do if e.kind=='natural' then e.material='mcl_core:stone' end end
        return c
    end
    local function get(p)
        local n = exact[p.x..':'..p.y..':'..p.z]
        if n then return {name=n.name,param2=n.param2} end
        return {name=p.y<=0 and 'mcl_core:stone' or 'air',param2=0}
    end
    local nose_access = {get_node=get, has_metadata=function() return false end, is_protected=function() return false end}
    local function timer() return false end
    for _,p in ipairs(nose.surfaces) do
        ground(p.x,p.z,p.y)
    end
    for _,p in ipairs(nose.surfaces) do
        local id = p.x..':'..p.y..':'..p.z
        if exact[id] and exact[id].name=='mcl_stairs:slab_cobble' then
            terr:set_node(p.x,p.z,p.y,{kind='obstacle',material='mcl_stairs:slab_cobble',protected=false})
        else
            terr:set_node(p.x,p.z,p.y,{kind='natural',material='mcl_core:cobble',protected=false})
        end
    end
    -- Non-seam ground: 15 up to the nose (x=10), 14 for the join and the next
    -- step, and 13 from x=16, which is the second drop.
    for x=-4,20 do for z=-5,20 do
        if not seam_at[x..':'..z] then ground(x,z, x<=10 and 15 or x<=15 and 14 or 13) end
    end end
    plans.set_shapes_dependency(dofile('src/road_shapes.lua'))
    local config={road_material='mcl_core:cobble',seam_access=nose_access,seam_has_timer=timer}
    local function route(points,patch)
        local E, last = points[1], points[#points]
        local headings = {}
        for i=1,#points-1 do headings[i]=0 end
        return {centerline=points,headings=headings,cost=0,metrics={},parameters={weights={},road_material='mcl_core:cobble'},
            request={start=E,goal=last,start_heading=1,start_seam=patch,provenance={
                start={origin='growth_seam',requested={x=E.x,y=E.y+0.5,z=E.z},ground=E,resolved=E},
                goal={requested={x=last.x,y=last.y+0.5,z=last.z},ground=last,resolved=last}}}}
    end
    -- The nose is locked full two nodes past the diagonal's end. The cardinal
    -- route drops one node just past the nose and again at x=16.
    local plan, why = plans.compose(terr, route({E,{x=12,y=14,z=8},{x=16,y=13,z=8}}, nose), config)
    assert(plan, why and (why.code..': '..tostring(why.reason)))
    local road_at = {}
    for _,w in ipairs(plan.writes) do
        assert(not seam_at[w.x..':'..w.z], 'seam column must not be written')
        if w.kind=='road' and w.z==8 then road_at[w.x]=w end
    end
    assert(road_at[11] and road_at[11].y==14, 'the column past the nose is one lower')
    -- The join is at most one full node: the nose (31 half-nodes) and the join column.
    local join=road_at[11]
    local join_top = join.name and join.name=='mcl_stairs:slab_cobble' and 2*join.y or 2*join.y+1
    assert(math.abs(31-join_top)<=2, 'join step is more than one node')
    -- The later drop (to y=13 at x=15) is slabbed on its high side at x=14.
    assert(road_at[14] and road_at[14].name=='mcl_stairs:slab_cobble' and road_at[15].y==13, road_at[14] and road_at[14].name)
    print('ok - diagonal seam nose composes a one-node downhill join and keeps the later slab')
end
