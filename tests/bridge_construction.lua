-- SPDX-License-Identifier: GPL-3.0-or-later
-- Real planner/composer/builder exercise for plan version 5 (bridges), in all
-- cardinal orientations, direct and routed. Modelled on the dock construction tests.
local raster=dofile('src/raster.lua')
local edges=dofile('src/edges.lua')
local planner=dofile('src/planner.lua')
local plans=dofile('src/plans.lua')
local build=dofile('src/build.lua')
local seam=dofile('src/seam.lua')
local surface=dofile('src/surface.lua')
local bridge=dofile('src/bridge_geometry.lua')
local fixture=dofile('tests/terrain.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster,edges))
planner.set_seam_dependencies(seam,raster); plans.set_seam_dependency(seam)
build.set_seam_dependencies(seam,raster); build.set_bridge_dependency(bridge)
local function key(p) return p.x..':'..p.y..':'..p.z end
local SPAN,FAR=6,8
local locked_inputs

local function setup(d,routed)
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
    local patch=assert(seam.derive(raster,source,surfaces,snapshot,surface.classify))
    local terrain=fixture.rectangle(-24,24,-24,24,0); terrain.owner='alice'
    terrain.bounds.min_y=-16; terrain.bounds.max_y=15
    for _,col in pairs(terrain.columns) do
        col.material='mcl_core:stone'
        for _,entry in pairs(col.band) do if entry.kind=='natural' then entry.material='mcl_core:stone' end end
    end
    local nodes={}
    for _,p in ipairs(patch.preserved) do nodes[key(p)]={name=p.name,param2=p.param2} end
    for _,p in ipairs(patch.surfaces) do terrain:set_node(p.x,p.z,p.y,{kind='natural',material='mcl_core:cobble',protected=false}) end
    local base=routed and 4 or 0
    local landing=point(base,0)
    local candidate={version=1,kind=routed and 'routed' or 'direct',material='mcl_core:wood',width=3,deck_y=0,
        deck_start_row=2,length=SPAN,heading=h,landing=landing,direction={x=dx,z=dz},observations={}}
    for row=0,FAR+1 do for side=-2,2 do for y=-16,15 do
        local p=point(base+row,y,side)
        local gap=row>=2 and row<=FAR-1
        local name=y<=-2 and 'mcl_core:stone' or y==-1 and (gap and 'mcl_core:water_source' or 'mcl_core:stone')
            or y==0 and (gap and 'air' or 'mcl_core:stone') or 'air'
        local cls=surface.classify({name=name,param2=0},false)
        p.name,p.param2,p.kind,p.material=name,0,cls.kind,cls.material
        p.has_metadata,p.has_timer,p.protected=false,false,false
        if row>=2 or routed then
            candidate.observations[#candidate.observations+1]=p
            nodes[key(p)]={name=name,param2=0}
        end
        if y==0 and gap then terrain.columns[p.x..':'..p.z].status='water' end
    end end end
    -- Direct bridges leave row 0 and 1 to the seam, whose nodes are already recorded.
    if not routed then
        for row=0,1 do for side=-2,2 do for y=-16,15 do
            local p=point(row,y,side)
            if not nodes[key(p)] then nodes[key(p)]={name=y<=0 and 'mcl_core:stone' or 'air',param2=0} end
        end end end
    end
    local access={get_node=function(p) return nodes[key(p)] or {name=p.y<=0 and 'mcl_core:stone' or 'air',param2=0} end,
        has_metadata=function() return false end,is_protected=function() return false end,
        get_natural_light=function() return 15 end}
    local timer=function() return false end
    local req={start=c,goal=landing,start_heading=h,start_seam=patch,bridge=candidate,provenance={
        start={origin='growth_seam',requested=point(0,0.5),ground=c,resolved=c},
        goal={requested=point(base,0.5),ground=landing,resolved=landing}}}
    if routed then req.goal_attachment={version=1,kind='bridge',headings={h}} end
    local config={road_material='mcl_core:cobble',seam_access=access,seam_has_timer=timer,
        bridge_geometry=bridge,bridge_classify=surface.classify}
    local route
    if routed then
        local search=assert(planner.new(terrain,req,config))
        local result=search:step({max_expansions=1000})
        while result.status=='running' do result=search:step({max_expansions=1000}) end
        assert(result.status=='succeeded',result.error and result.error.reason)
        route=result.route
    else
        route={request=req,centerline={c},headings={},parameters={road_material='mcl_core:cobble'},metrics={},cost=0}
    end
    return {point=point,terrain=terrain,nodes=nodes,access=access,timer=timer,req=req,config=config,
        route=route,patch=patch,candidate=candidate,h=h,dx=dx,dz=dz,base=base}
end

local function run(env,plan,opts)
    opts=opts or {}
    local queue,writes,outcome={}, {},nil
    local count=0
    local access=opts.access or env.access
    local job,err=build.new(plan,{after=function(_,f) queue[#queue+1]=f end,load=function() end,
        now=function() return 0 end,access=access,has_timer=env.timer,classify=surface.classify,
        write=function(p,n) count=count+1; writes[key(p)]=n; if not opts.dry then env.nodes[key(p)]=n end end},
        function(e) outcome=e or 'ok' end)
    if not job then return nil,err,writes,count end
    while #queue>0 do table.remove(queue,1)() end
    return outcome,nil,writes,count
end

local shape_spy={layout=function(input)
    locked_inputs=input
    local out={}
    -- Unlocked columns become slabs, so a cap that is not locked shows up as a slab write.
    for i,p in ipairs(input) do
        out[i]={x=p.x,y=p.y,z=p.z,name=p.locked and 'mcl_core:cobble' or 'mcl_stairs:slab_cobble',param2=0}
    end
    return out
end}
plans.set_shapes_dependency(shape_spy)

for _,routed in ipairs({false,true}) do
for _,d in ipairs({{1,0,0},{0,1,2},{-1,0,4},{0,-1,6}}) do
    local env=setup(d,routed)
    local point,base=env.point,env.base
    local plan,why=plans.compose(env.terrain,env.route,env.config); assert(plan,why and why.reason)
    assert(plan.version==5 and plan.dock==nil and plan.bridge.geometry.kind==(routed and 'routed' or 'direct'))
    assert(plan.request.bridge and plan.request.terminal_dock==nil)
    assert(#plan.bridge.geometry.observations<#env.candidate.observations,'observations are trimmed')
    assert(plan.bridge.far.centerline[1].x==point(base+FAR+1,0).x and plan.bridge.far.headings[1]==env.h)
    assert(#plan.centerline==(routed and 2 or 1),'deck is never part of the centerline')
    local decks={}
    for _,w in ipairs(plan.writes) do if w.kind=='deck' then decks[key(w)]=w end end
    local n=0
    for row=2,FAR-1 do for side=-1,1 do
        local w=decks[key(point(base+row,0,side))]; assert(w and w.material=='mcl_core:wood'); n=n+1
    end end
    local total=0; for _ in pairs(decks) do total=total+1 end
    assert(total==n and n==18)
    -- Far edge writes road on rows F..F+6.
    local far_road
    for _,w in ipairs(plan.writes) do if w.kind=='road' and key(w)==key(point(base+FAR+4,0,0)) then far_road=w end end
    assert(far_road and far_road.name=='mcl_stairs:slab_cobble','far edge beyond its cap is shaped')
    -- Caps at row 1 and row F are locked full cobble in the shape layout.
    local lock={}
    for _,p in ipairs(locked_inputs) do lock[p.x..':'..p.z]=p.locked end
    for side=-1,1 do
        for _,row in ipairs({base+1,base+FAR}) do
            local p=point(row,0,side); local l=lock[p.x..':'..p.z]
            -- A direct bridge's row-1 cap is a preserved seam surface, not a layout input.
            assert(l or (l==nil and not routed and row==base+1),'cap column must be locked')
        end
    end
    local slabs=0
    local materials=dofile('src/road_materials.lua')
    for _,w in ipairs(plan.writes) do
        if w.kind=='road' then
            local col=w.x..':'..w.z
            if w.name=='mcl_stairs:slab_cobble' then slabs=slabs+1 end
            for side=-1,1 do for _,row in ipairs({base+1,base+FAR}) do
                local q=point(row,0,side)
                -- A locked cap is a full road block: cobble, or a worn family (road_materials WEAR).
                if col==q.x..':'..q.z then assert(w.name==nil or (materials.is_road_full(w.name) and w.param2==0),'locked cap must be a full road write') end
            end end
        end
    end
    assert(slabs>0,'the spy layout must shape unlocked columns')
    -- Version guard and exclusivity.
    for _,v in ipairs({1,3,4}) do
        local p2={}; for k,x in pairs(plan) do p2[k]=x end; p2.version=v
        local _,e=run(env,p2,{dry=true}); assert(e and e.reason=='bridge requires version 5',v)
    end
    do
        local r3={}; for k,v in pairs(env.route) do r3[k]=v end
        local q={}; for k,v in pairs(env.req) do q[k]=v end
        q.terminal_dock={version=2}
        r3.request=q
        local cfg={}; for k,v in pairs(env.config) do cfg[k]=v end
        cfg.dock_geometry={evidence=function() end,direct_join=function() end}; cfg.dock_classify=surface.classify
        local x,e=plans.compose(env.terrain,r3,cfg); assert(not x and e.code=='invalid_config')
    end
    -- The same request cannot compose without a seam, a goal match, or dependencies.
    local broken={}; for k,v in pairs(env.config) do broken[k]=v end
    broken.bridge_geometry=nil
    local _,e1=plans.compose(env.terrain,env.route,broken); assert(e1 and e1.code=='invalid_config')
    local capped={}; for k,v in pairs(env.config) do capped[k]=v end
    capped.max_writes=5
    local rejected,cap_error=plans.compose(env.terrain,env.route,capped)
    assert(not rejected and cap_error.code=='write_budget')
    if routed then
        local copyreq={}; for k,v in pairs(env.req) do copyreq[k]=v end
        copyreq.goal_attachment={version=1,kind='bridge',headings={(env.h+2)%8}}
        local r2={}; for k,v in pairs(env.route) do r2[k]=v end; r2.request=copyreq
        local x,e=plans.compose(env.terrain,r2,env.config); assert(not x and e.code=='composition_failed')
        copyreq.goal_attachment=nil
        x,e=plans.compose(env.terrain,r2,env.config); assert(not x and e.code=='composition_failed')
    else
        local copyreq={}; for k,v in pairs(env.req) do copyreq[k]=v end
        copyreq.goal_attachment={version=1,kind='bridge',headings={env.h}}
        local r2={}; for k,v in pairs(env.route) do r2[k]=v end; r2.request=copyreq
        local x,e=plans.compose(env.terrain,r2,env.config); assert(not x and e.code=='composition_failed')
    end

    -- Preflight rejects a changed deck or headroom node with zero writes.
    local function stale(row,y,side,name)
        local p=point(base+row,y,side)
        local old=env.nodes[key(p)]
        env.nodes[key(p)]={name=name,param2=0}
        local outcome,err,_,writes=run(env,plan,{dry=true})
        env.nodes[key(p)]=old
        assert(not err and type(outcome)=='table' and outcome.code=='stale_plan' and writes==0,
            'row '..row..' y '..y..': '..tostring(outcome and outcome.code or outcome))
    end
    stale(3,0,0,'mcl_core:stone')             -- deck node
    stale(4,2,1,'mcl_core:stone')             -- headroom node
    stale(4,-1,-1,'mcl_core:stone')           -- support node
    stale(5,0,0,'mcl_core:lava_source')       -- changed to liquid
    local dark={get_node=env.access.get_node,has_metadata=env.access.has_metadata,
        is_protected=env.access.is_protected,get_natural_light=function() return 0 end}
    local outcome,_,_,writes=run(env,plan,{access=dark,dry=true})
    assert(type(outcome)=='table' and outcome.code=='stale_plan' and writes==0)
    local protected={get_node=env.access.get_node,has_metadata=env.access.has_metadata,
        get_natural_light=env.access.get_natural_light,
        is_protected=function(p) return key(p)==key(point(base+3,0,0)) end}
    outcome,_,_,writes=run(env,plan,{access=protected,dry=true})
    assert(type(outcome)=='table' and writes==0)

    -- Tampered plans fail the independent preflight before any block loads.
    local function tampered(mutate,label)
        local copy=function(v) local function c(x) if type(x)~='table' then return x end local r={} for k,y in pairs(x) do r[k]=c(y) end return r end return c(v) end
        local p2=copy(plan); mutate(p2)
        local _,err=run(env,p2,{dry=true})
        assert(err and err.code=='build_failed',label)
    end
    tampered(function(p) for i,w in ipairs(p.writes) do if w.kind=='deck' then table.remove(p.writes,i) break end end end,'missing deck write')
    tampered(function(p) for _,w in ipairs(p.writes) do if w.kind=='deck' then w.material='mcl_core:stone' break end end end,'wrong deck material')
    tampered(function(p) for _,w in ipairs(p.writes) do if w.kind=='deck' then w.y=w.y+1 break end end end,'raised deck write')
    tampered(function(p) p.bridge.geometry.length=SPAN-1 end,'geometry differs from request')
    tampered(function(p) p.bridge=nil end,'missing bridge')
    tampered(function(p) p.request.bridge=nil end,'missing request bridge')
    tampered(function(p) p.version=4 end,'bridge needs version 5')
    tampered(function(p) p.bridge.far.centerline[1].x=p.bridge.far.centerline[1].x+4 end,'far edge moved')
    tampered(function(p) p.bridge.far.headings[1]=(env.h+2)%8 end,'far edge heading')
    tampered(function(p) for _,w in ipairs(p.writes) do
        if w.kind=='road' and key(w)==key(point(base+FAR,0,0)) then w.name='mcl_stairs:slab_cobble'; w.param2=0 end end end,'slab cap')
    tampered(function(p) p.writes[#p.writes+1]={x=point(base+3,0).x,y=-1,z=point(base+3,0).z,kind='fill',material='mcl_core:stone'} end,'write beside deck')
    tampered(function(p) p.request.goal_attachment={version=1,kind='bridge',headings={routed and (env.h+2)%8 or env.h}} end,
        'attachment mismatch')
    build.set_bridge_dependency(nil)
    local _,err=run(env,plan,{dry=true}); assert(err and err.code=='build_failed')
    build.set_bridge_dependency(bridge)

    if routed then
        -- A road column forced beside or onto the deck (or onto the far edge) is rejected
        -- by compose and, independently, by the builder.
        local last=env.route.centerline[#env.route.centerline]
        local function wrap(extra)
            local w={join=raster.join,terminal_segment=raster.terminal_segment}
            w.segment=function(a,b)
                local seg,err=raster.segment(a,b)
                if seg and a.x==0 and a.z==0 and b.x==last.x and b.z==last.z then
                    seg.columns[#seg.columns+1]={x=extra.x,y=0,z=extra.z}
                end
                return seg,err
            end
            return w
        end
        local cases={
            {point(base+3,0,2),'bridge deck touches road beyond its caps','bridge deck touches road beyond its caps'},
            {point(base+3,0,0),'bridge deck overlaps road','bridge deck overlaps road'},
            {point(base+FAR+2,0,0),'far edge overlaps approach','bridge far edge overlaps approach'},
        }
        for _,c in ipairs(cases) do
            local w=wrap(c[1])
            assert(plans.set_dependencies(w,edges))
            local x,e=plans.compose(env.terrain,env.route,env.config)
            assert(plans.set_dependencies(raster,edges))
            assert(not x and e.code=='composition_failed' and e.reason:find(c[2],1,true),c[2]..': '..tostring(e and e.reason))
            build.set_seam_dependencies(seam,w)
            local _,be=run(env,plan,{dry=true})
            build.set_seam_dependencies(seam,raster)
            assert(be and be.code=='build_failed' and be.reason==c[3],c[3]..': '..tostring(be and be.reason))
        end
        tampered(function(p)
            local n=0
            for _,w in ipairs(p.writes) do
                if w.kind=='road' and key(w)==key(point(base+1,0,0)) then w.name='mcl_stairs:slab_cobble'; w.param2=0; n=n+1 end
            end
            assert(n==1,'row-1 cap write exists')
        end,'slab at row 1')
    end

    -- Successful construction writes the deck and leaves the seam untouched.
    local outcome2,err2,written=run(env,plan)
    assert(not err2 and outcome2=='ok',type(outcome2)=='table' and outcome2.reason or tostring(err2 and err2.reason))
    for row=2,FAR-1 do for side=-1,1 do
        local w=written[key(point(base+row,0,side))]; assert(w and w.name=='mcl_core:wood')
    end end
    for _,p in ipairs(env.patch.preserved) do assert(not written[key(p)],'source seam must remain preserved') end
end end

-- A replaceable plant above the deck is cleared with the deck.
do
    local env=setup({1,0,0},false)
    local p=env.point(4,1,0)
    local old=nil
    for _,o in ipairs(env.candidate.observations) do
        if key(o)==key(p) then o.name='mcl_flowers:tallgrass'; local c=surface.classify({name=o.name,param2=0},false); o.kind,o.material=c.kind,c.material; old=o end
    end
    assert(old and old.kind=='replaceable')
    env.nodes[key(p)]={name='mcl_flowers:tallgrass',param2=0}
    local plan,why=plans.compose(env.terrain,env.route,env.config); assert(plan,why and why.reason)
    local cleared
    for _,w in ipairs(plan.writes) do if w.kind=='air' and key(w)==key(p) then cleared=w end end
    assert(cleared,'replaceable headroom must be cleared')
    local outcome,err,written=run(env,plan)
    assert(not err and outcome=='ok'); assert(written[key(p)].name=='air')
    -- Without the clear the preflight rejects the plan.
    local env2=setup({1,0,0},false)
    for _,o in ipairs(env2.candidate.observations) do
        if key(o)==key(p) then o.name='mcl_flowers:tallgrass'; local c=surface.classify({name=o.name,param2=0},false); o.kind,o.material=c.kind,c.material end
    end
    env2.nodes[key(p)]={name='mcl_flowers:tallgrass',param2=0}
    local plan2=assert(plans.compose(env2.terrain,env2.route,env2.config))
    for i=#plan2.writes,1,-1 do if plan2.writes[i].kind=='air' and key(plan2.writes[i])==key(p) then table.remove(plan2.writes,i) end end
    local _,err2=run(env2,plan2,{dry=true}); assert(err2 and err2.code=='build_failed')
end

-- Ragged banks and a two-node plant under the deck (issue #155): ground at deck
-- level in side lanes is replaced by planks, the plant's bottom half is cleared,
-- and the preflight checks both independently.
for _,routed in ipairs({false,true}) do
for _,d in ipairs({{1,0,0},{0,1,2},{-1,0,4},{0,-1,6}}) do
    local function ragged()
        local env=setup(d,routed)
        local function put(row,side,y,name)
            local p=env.point(env.base+row,y,side)
            for _,o in ipairs(env.candidate.observations) do
                if key(o)==key(p) then
                    local c=surface.classify({name=name,param2=0},false)
                    o.name,o.kind,o.material=name,c.kind,c.material
                end
            end
            env.nodes[key(p)]={name=name,param2=0}
            return p
        end
        for _,rc in ipairs({{2,1},{3,1},{7,-1}}) do put(rc[1],rc[2],0,'mcl_core:dirt_with_grass'); put(rc[1],rc[2],-1,'mcl_core:dirt') end
        put(5,0,-1,'mcl_flowers:double_grass'); put(5,0,0,'mcl_flowers:double_grass_top')
        put(4,-1,-1,'mcl_flowers:dandelion')
        -- A routed request carries its own copy of the candidate, taken at search time.
        env.route.request.bridge=env.candidate
        return env,put
    end
    local env,put=ragged()
    local plan,why=plans.compose(env.terrain,env.route,env.config); assert(plan,why and why.reason)
    local clear=env.point(env.base+5,-1,0)
    local clears,decks=0,0
    for _,w in ipairs(plan.writes) do
        if w.kind=='air' and key(w)==key(clear) then clears=clears+1 end
        if w.kind=='deck' then decks=decks+1 end
        assert(not (w.y==-1 and key(w)~=key(clear) and w.kind~='fill' and w.kind~='road'),'only the plant half is written below the deck')
    end
    assert(clears==1 and decks==18,'one plant clear and a full flat deck '..clears..' '..decks)
    local outcome,err,written=run(env,plan)
    assert(not err and outcome=='ok',type(outcome)=='table' and outcome.reason or tostring(err and err.reason))
    for row=2,FAR-1 do for side=-1,1 do
        local w=written[key(env.point(env.base+row,0,side))]; assert(w and w.name=='mcl_core:wood','plank at row '..row)
    end end
    assert(written[key(clear)].name=='air' and env.nodes[key(clear)].name=='air','no orphan plant half')
    assert(not written[key(env.point(env.base+4,-1,-1))],'a single plant stays')
    -- A tampered plan without the plant clear, or with an unplanned write below the deck, is rejected.
    local env2=ragged()
    local plan2=assert(plans.compose(env2.terrain,env2.route,env2.config))
    for i=#plan2.writes,1,-1 do if plan2.writes[i].kind=='air' and key(plan2.writes[i])==key(clear) then table.remove(plan2.writes,i) end end
    local _,e2=run(env2,plan2,{dry=true}); assert(e2 and e2.code=='build_failed','missing plant clear')
    local env3=ragged()
    local plan3=assert(plans.compose(env3.terrain,env3.route,env3.config))
    local other=env3.point(env3.base+4,-1,-1)
    plan3.writes[#plan3.writes+1]={x=other.x,y=other.y,z=other.z,kind='air'}
    local _,e3=run(env3,plan3,{dry=true}); assert(e3 and e3.code=='build_failed','unplanned write below the deck')
    -- Ground that changed under a planned plank, or a protected ragged node, stops the build.
    local ground=env.point(env.base+2,0,1)
    local env4=ragged(); env4.nodes[key(ground)]={name='mcl_core:stone',param2=0}
    local plan4=assert(plans.compose(env4.terrain,env4.route,env4.config))
    env4.nodes[key(ground)]={name='mcl_core:dirt_with_grass',param2=0}
    local protected={get_node=env4.access.get_node,has_metadata=env4.access.has_metadata,
        get_natural_light=env4.access.get_natural_light,is_protected=function(p) return key(p)==key(ground) end}
    local o4,_,_,w4=run(env4,plan4,{access=protected,dry=true})
    assert(type(o4)=='table' and w4==0,'protected ragged node')
    -- Compose refuses a protected ragged node outright.
    local env5,put5=ragged()
    for _,o in ipairs(env5.candidate.observations) do if key(o)==key(ground) then o.protected=true end end
    local x5,e5=plans.compose(env5.terrain,env5.route,env5.config); assert(not x5 and e5.code=='composition_failed')
    -- Isolated ground mid-span is not composed.
    local env6,put6=ragged(); put6(5,1,0,'mcl_core:dirt_with_grass')
    local x6,e6=plans.compose(env6.terrain,env6.route,env6.config); assert(not x6 and e6.code=='composition_failed')
end end

-- A far bank that is not at deck height is not a bridge.
do
    local env=setup({1,0,0},false)
    local P=env.point(FAR+1,0)
    env.terrain:set_node(P.x,P.z,0,{kind='natural',material='mcl_core:stone',protected=false})
    local col=env.terrain.columns[P.x..':'..P.z]
    local saved=col.ground_y; col.ground_y=1
    local plan,err=plans.compose(env.terrain,env.route,env.config)
    assert(not plan and err.code,'raised far point must be rejected')
    col.ground_y=saved
end
plans.set_shapes_dependency(nil)
print('ok - bridge composition, safety and construction (direct and routed, all orientations)')
