-- SPDX-License-Identifier: GPL-3.0-or-later
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local planner = dofile('src/planner.lua')
local plans = dofile('src/plans.lua')
local fixture = dofile('tests/terrain.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster,edges))
local count = 0
local function test(name, f)
    local ok, err = pcall(f); if not ok then error(name .. ': ' .. tostring(err)) end
    count = count + 1
end
local function request(a,b)
    local function ep(p) return {requested={x=p.x,y=p.y+0.5,z=p.z},ground=p,resolved=p} end
    return {start=a,goal=b,provenance={start=ep(a),goal=ep(b)}}
end
local function route(t,a,b)
    local s = assert(planner.new(t,request(a,b)))
    local result = s:step({max_expansions=1000})
    while result.status == 'running' do result = s:step({max_expansions=1000}) end
    assert(result.status == 'succeeded', result.error and result.error.reason)
    return result.route
end
local function lookup(list,x,y,z)
    for _,p in ipairs(list) do if p.x==x and p.y==y and p.z==z then return p end end
end
local function ordered(list)
    for i=2,#list do local a,b=list[i-1],list[i]
        assert(a.x<b.x or a.x==b.x and (a.z<b.z or a.z==b.z and a.y<b.y))
    end
end
test('planner integration, overlapping caps and semantic footprint', function()
    local t=fixture.rectangle(-3,12,-3,8,0); t.owner='alice'; t.version=1
    local a,b={x=0,y=0,z=0},{x=8,y=0,z=4}
    local r=route(t,a,b); local p=assert(plans.compose(t,r,{road_material='cobble'}))
    assert(p.owner=='alice' and p.version==1 and p.planner_version==1 and p.raster_version==1)
    assert(p.request.provenance.goal.resolved.x==8 and p.metrics.length>0)
    assert(#p.writes==38 and p.metrics.road_count==38 and p.metrics.write_count==38)
    assert(#p.expectations==38*5 and lookup(p.expectations,0,-1,0).kind=='natural')
    assert(lookup(p.expectations,0,3,0).kind=='air')
    ordered(p.writes); ordered(p.expectations)
    local again=assert(plans.compose(t,r,{road_material='cobble'}))
    for i,v in ipairs(p.writes) do local q=again.writes[i]; assert(v.x==q.x and v.y==q.y and v.z==q.z and v.kind==q.kind) end
    p.request.start.x=99; assert(r.request.start.x==0 and t.get_column(0,0).ground_y==0)
end)
test('fill, excavation, no-op road and protected unchanged clearance', function()
    local t=fixture.rectangle(-2,6,-2,2,0)
    t:set_column(2,1,-2); t:set_column(2,-1,2)
    t:set_node(0,0,0,{kind='natural',material='cobble',protected=false})
    t:set_node(0,0,1,{kind='air',protected=true})
    local r=route(t,{x=0,y=0,z=0},{x=4,y=0,z=0})
    local p=assert(plans.compose(t,r,{road_material='cobble'}))
    assert(not lookup(p.writes,0,0,0) and lookup(p.expectations,0,0,0).material=='cobble')
    assert(lookup(p.expectations,0,1,0).protected and not lookup(p.writes,0,1,0))
    assert(lookup(p.writes,2,-1,1).kind=='fill')
    assert(lookup(p.expectations,2,-2,1).kind=='natural')
    assert(lookup(p.writes,2,1,-1).kind=='air' and lookup(p.writes,2,2,-1).kind=='air')
    assert(p.metrics.fill_count==1 and p.metrics.cut_count==2 and p.metrics.road_count==20)
end)
test('double ferns are cleared across the complete planned footprint', function()
    local t=fixture.rectangle(-2,6,-2,2,0)
    -- A two-node cut places the fern top beyond ordinary headroom.
    t:set_column(2,1,2)
    local function fern(x,z,y)
        t:set_node(x,z,y,{kind='replaceable',material='mcl_flowers:double_fern',protected=false})
        t:set_node(x,z,y+1,{kind='replaceable',material='mcl_flowers:double_fern_top',protected=false})
    end
    fern(2,1,3); fern(2,0,1)
    local a,b={x=0,y=0,z=0},{x=4,y=0,z=0}
    local r=route(t,a,b)
    local p=assert(plans.compose(t,r,{road_material='cobble'}))
    local constraints={preserved={['2:4:1']=true},reserved={},caps={}}
    local blocked=edges.evaluate(t,a,{i=0,j=0},0,{road_material='cobble',constraints=constraints})
    assert(not blocked.ok and blocked.code=='connector')
    for _,pos in ipairs({{2,1,3},{2,1,4},{2,0,1},{2,0,2}}) do
        local x,z,y=pos[1],pos[2],pos[3]
        assert(lookup(p.writes,x,y,z).kind=='air')
        assert(lookup(p.expectations,x,y,z).kind=='replaceable')
    end
    local _,budget=plans.compose(t,r,{road_material='cobble',max_writes=#p.writes-1})
    assert(budget.code=='write_budget' and budget.observed==#p.writes)
    local top=t.get_column(2,1).band[2]
    top.protected=true
    local _,err=plans.compose(t,r,{road_material='cobble'})
    assert(err and err.code=='composition_failed')
    top.protected=false; top.kind='obstacle'
    _,err=plans.compose(t,r,{road_material='cobble'})
    assert(err and err.code=='composition_failed')
    top.kind='replaceable'; t.get_column(2,1).band[2]=nil
    _,err=plans.compose(t,r,{road_material='cobble'})
    assert(err and err.code=='composition_failed')
end)
test('raised road over grass path uses full dirt fill and retains the path expectation', function()
    local t=fixture.rectangle(-2,6,-2,2,0)
    local col=t:set_column(2,1,-2)
    col.material='mcl_core:grass_path'
    col.fill_material='mcl_core:dirt'
    col.band[0].material='mcl_core:grass_path'
    col.band[-1].material='mcl_core:dirt'
    col.band[-2].material='mcl_core:dirt'
    local r=route(t,{x=0,y=0,z=0},{x=4,y=0,z=0})
    local p=assert(plans.compose(t,r,{road_material='cobble'}))
    local fill=lookup(p.writes,2,-1,1)
    assert(fill and fill.kind=='fill' and fill.material=='mcl_core:dirt')
    assert(lookup(p.expectations,2,-2,1).material=='mcl_core:grass_path')
end)
test('write cap and invalid terrain fail before returning a plan', function()
    local t=fixture.rectangle(-2,6,-2,2,0); local r=route(t,{x=0,y=0,z=0},{x=4,y=0,z=0})
    local p,e=plans.compose(t,r,{road_material='cobble',max_writes=20})
    assert(not p and e.code=='write_budget' and e.observed==21)
    t:set_node(2,0,1,{kind='obstacle',protected=false})
    p,e=plans.compose(t,r,{road_material='cobble'}); assert(not p and e.code=='composition_failed')
end)
test('reject inconsistent centerline and nonconsecutive profile overlaps', function()
    local t=fixture.rectangle(-6,10,-6,10,0)
    local r=route(t,{x=0,y=0,z=0},{x=4,y=0,z=0})
    r.headings[1]=1
    local p,e=plans.compose(t,r,{road_material='cobble'}); assert(not p and e.code=='composition_failed')
    -- A synthetic raster supplies a conflicting distant overlap, independently of joins.
    local calls=0
    local fake={join=raster.join,segment=function(a,b)
        calls=calls+1; local s=assert(raster.segment(a,b))
        if calls==2 then s.columns[#s.columns+1]={x=0,z=0,y=1} end
        return s
    end}
    assert(plans.set_dependencies(fake,edges))
    t=fixture.rectangle(-2,10,-2,2,0); r=route(t,{x=0,y=0,z=0},{x=8,y=0,z=0})
    p,e=plans.compose(t,r,{road_material='cobble'}); assert(not p and e.code=='composition_failed')
    assert(plans.set_dependencies(raster,edges))
end)
test('existing road of another family stays in place without a write', function()
    local t=fixture.rectangle(-2,6,-2,2,0)
    local a,b={x=0,y=0,z=0},{x=4,y=0,z=0}
    local r=route(t,a,b)
    t:set_node(2,0,0,{kind='natural',material='mcl_core:stonebrick',protected=true})
    local p=assert(plans.compose(t,r,{road_material='mcl_core:cobble'}))
    assert(not lookup(p.writes,2,0,0) and lookup(p.expectations,2,0,0).protected)
    assert(lookup(p.writes,1,0,0))
end)
test('protected no-op road and differing protected material', function()
    local t=fixture.rectangle(-2,6,-2,2,0)
    local a,b={x=0,y=0,z=0},{x=4,y=0,z=0}
    local r=route(t,a,b)
    t:set_node(2,0,0,{kind='natural',material='cobble',protected=true})
    local p=assert(plans.compose(t,r,{road_material='cobble'}))
    assert(not lookup(p.writes,2,0,0) and lookup(p.expectations,2,0,0).protected)
    local s=assert(planner.new(t,request(a,b),{road_material='cobble'}))
    local report=s:step({max_expansions=1000})
    assert(report.status=='succeeded')
    local _,e=plans.compose(t,r,{road_material='other'})
    assert(e.code=='composition_failed' and e.reason:find('protected'))
end)
test('invalid provenance and false write cap are rejected', function()
    local t=fixture.rectangle(-2,10,-2,2,0)
    local r=route(t,{x=0,y=0,z=0},{x=8,y=0,z=0})
    local _,e=plans.compose(t,r,{road_material='cobble',max_writes=false})
    assert(e.code=='invalid_config')
    r.request.provenance.start.ground.x=99
    _,e=plans.compose(t,r,{road_material='cobble'})
    assert(e.code=='invalid_endpoint')
    r.request.provenance.start.ground.x=0
    r.request.provenance.goal.requested.y=10
    _,e=plans.compose(t,r,{road_material='cobble'})
    assert(e.code=='invalid_endpoint')
end)
test('interned material identity is retained and mismatches fail', function()
    local material,other = {id='cobble'}, {id='cobble'}
    material.self = material -- Interned identifiers are opaque and may be cyclic.
    local t=fixture.rectangle(-2,10,-2,2,0)
    local a,b={x=0,y=0,z=0},{x=8,y=0,z=0}
    t:set_node(6,0,0,{kind='natural',material=material,protected=true})
    local config={road_material=material}
    local search=assert(planner.new(t,request(a,b),config))
    local initial=search:step({max_expansions=1})
    assert(initial.status=='running')
    config.road_material=other
    local result=search:step({max_expansions=1000})
    assert(result.status=='succeeded' and result.route.parameters.road_material==material)
    local plan=assert(plans.compose(t,result.route,{road_material=material}))
    assert(plan.parameters.road_material==material and lookup(plan.expectations,6,0,0).material==material)
    assert(not lookup(plan.writes,6,0,0))
    local _,err=plans.compose(t,result.route,{road_material=other})
    assert(err.code=='invalid_config')
end)
test('connector reserves its approach and composes exact expectations', function()
    local t=fixture.rectangle(-12,24,-12,12,0)
    local a,b={x=0,y=0,z=0},{x=8,y=0,z=0}
    local req=request(a,b)
    local c={version=1,landing={x=0,y=0,z=0},direction={x=1,z=0},width=2,
        path={{x=-4.25,y=0,z=0},{x=-3.75,y=0,z=0}},preserved={},
        transition={surfaces={},writes={},expectations={}}}
    for z=0,1 do for y=-1,3 do
        c.preserved[#c.preserved+1]={x=-4,y=y,z=z,
            name=y==-1 and 'mcl_core:stone' or y==0 and 'mcl_stairs:slab_cobble' or 'air',
            param2=0,has_metadata=false,protected=false}
    end end
    for x=-3,1 do for z=-1,1 do
        local tr=c.transition
        tr.surfaces[#tr.surfaces+1]={x=x,y=0,z=z}
        tr.writes[#tr.writes+1]={x=x,y=0,z=z,kind='road'}
        for y=-1,3 do tr.expectations[#tr.expectations+1]={x=x,y=y,z=z,kind=y<=0 and 'natural' or 'air',material=y<=0 and 'stone' or nil,protected=false} end
    end end
    req.provenance.start.connector=c
    req.provenance.start.ground={x=-4,y=0,z=0}
    req.provenance.start.requested={x=-4.25,y=0,z=0}
    local constraints=assert(edges.connector_constraints(req.provenance))
    assert(not edges.evaluate(t,a,{i=0,j=0},4,{road_material='cobble',constraints=constraints}).ok)
    assert(edges.evaluate(t,a,{i=0,j=0},0,{road_material='cobble',constraints=constraints}).ok)
    -- A later diagonal must account for its full support footprint, even away
    -- from either endpoint and even though the contact is read-only.
    c.preserved[#c.preserved+1]={x=7,y=-1,z=3,name='mcl_core:stone',param2=0,has_metadata=false,protected=false}
    constraints=assert(edges.connector_constraints(req.provenance))
    local diagonal=edges.evaluate(t,a,{i=1,j=0},1,{road_material='cobble',constraints=constraints})
    assert(not diagonal.ok and diagonal.code=='connector')
    local s=assert(planner.new(t,req,{road_material='cobble'}))
    local result=s:step({max_expansions=1000}); assert(result.status=='succeeded')
    local plan=assert(plans.compose(t,result.route,{road_material='cobble'}))
    assert(plan.version==2 and plan.connector_version==1)
    assert(lookup(plan.expectations,-4,0,0).name=='mcl_stairs:slab_cobble')
    assert(not lookup(plan.writes,-4,0,0) and lookup(plan.writes,-3,0,0))
    local detour=request(a,{x=16,y=0,z=0})
    detour.provenance.start=req.provenance.start
    c.preserved[#c.preserved+1]={x=8,y=-1,z=0,name='mcl_core:stone',param2=0,has_metadata=false,protected=false}
    local search=assert(planner.new(t,detour,{road_material='cobble'}))
    local alternative=search:step({max_expansions=1000})
    while alternative.status=='running' do alternative=search:step({max_expansions=1000}) end
    assert(alternative.status=='succeeded',alternative.error and alternative.error.reason)
    local bent=false
    for _,point in ipairs(alternative.route.centerline) do if point.z~=0 then bent=true end end
    assert(bent,'route must detour around preserved support')
    assert(plans.compose(t,alternative.route,{road_material='cobble'}))
    for _,position in ipairs({{-4,0,0},{-4,-1,1},{-4,3,1}}) do
        local p=lookup(c.preserved,position[1],position[2],position[3]); local old=p.x
        p.x=old-6
        local accepted=edges.connector_constraints(req.provenance)
        assert(not accepted, 'missing preserved surface, support or clearance must be rejected')
        p.x=old
    end
    local seam=lookup(c.transition.surfaces,-3,0,1); seam.z=8
    assert(not edges.connector_constraints(req.provenance), 'incomplete width seam must be rejected')
    seam.z=1
    seam.y=1
    assert(not edges.connector_constraints(req.provenance), 'one-node transition step must be rejected')
    seam.y=0
    local cap_write=lookup(c.transition.writes,-1,0,0)
    cap_write.kind='air'
    local broken=assert(edges.connector_constraints(req.provenance))
    assert(not edges.evaluate(t,a,{i=0,j=0},0,{road_material='cobble',constraints=broken}).ok,
        'landing cap operation mismatch must reject the edge')
    cap_write.kind='road'
    c.path[1].x=-8
    result.route.request.provenance.start.connector=c
    local _,seam_error=plans.compose(t,result.route,{road_material='cobble'})
    assert(seam_error and seam_error.code=='invalid_endpoint')
    c.path[1].x=-4.25
    c.transition.writes[1].kind='air'
    result.route.request.provenance.start.connector=c
    local _,err=plans.compose(t,result.route,{road_material='cobble'})
    assert(err and err.code=='composition_failed')
end)
-- Shaped road nodes (src/road_shapes.lua): names and param2 only, never the write set.
local shapes = dofile('src/road_shapes.lua')
assert(plans.set_shapes_dependency(shapes) == nil)
local function cobble_route(t,a,b)
    local s = assert(planner.new(t,request(a,b),{road_material='mcl_core:cobble'}))
    local result = s:step({max_expansions=5000})
    while result.status == 'running' do result = s:step({max_expansions=5000}) end
    assert(result.status == 'succeeded', result.error and result.error.reason)
    return result.route
end
local function two_steps()
    local t = fixture.rectangle(-4,40,-4,4,0)
    for x=0,40 do for z=-4,4 do t:set_column(x,z,(x>=6 and 1 or 0)+(x>=10 and 1 or 0)) end end
    return t
end
test('shaped roads change only road names and param2, never the write set', function()
    local t = two_steps()
    local r = cobble_route(t,{x=0,y=0,z=0},{x=24,y=2,z=0})
    local shaped = assert(plans.compose(t,r,{road_material='mcl_core:cobble'}))
    local full = assert(plans.compose(t,r,{road_material='mcl_core:cobble',shapes=false}))
    assert(#shaped.writes == #full.writes and #shaped.expectations == #full.expectations)
    assert(shaped.metrics.write_count == full.metrics.write_count)
    local named = 0
    for i,w in ipairs(shaped.writes) do
        local f = full.writes[i]
        assert(w.x==f.x and w.y==f.y and w.z==f.z and w.kind==f.kind and w.material==f.material)
        assert(f.name == nil and f.param2 == nil)
        if w.name then named = named + 1 end
    end
    for i,p in ipairs(shaped.expectations) do
        local q = full.expectations[i]
        assert(p.x==q.x and p.y==q.y and p.z==q.z and p.kind==q.kind and p.material==q.material)
    end
    assert(named > 0, 'sloped fixture must produce shaped writes')
    -- The high side of each one-node rise is a bottom slab; the rising road is cobble elsewhere.
    -- Full blocks may now wear (road_materials WEAR): any named full block is a road full block.
    local materials = dofile('src/road_materials.lua')
    for _,w in ipairs(shaped.writes) do
        if w.name and materials.kind_of(w.name) == 'full' then
            assert(materials.is_road_full(w.name) and w.param2 == 0)
        elseif w.name then
            assert(w.name == 'mcl_stairs:slab_cobble' and w.param2 == 0)
            assert((w.x == 6 and w.y == 1) or (w.x == 10 and w.y == 2))
        end
    end
end)
test('disabling shapes or using a non-cobble road stamps nothing', function()
    local t = two_steps()
    local r = cobble_route(t,{x=0,y=0,z=0},{x=24,y=2,z=0})
    local off = assert(plans.compose(t,r,{road_material='mcl_core:cobble',shapes=false}))
    for _,w in ipairs(off.writes) do assert(w.name == nil and w.param2 == nil) end
    -- Shaping applies to cobble roads only.
    local plain = route(t,{x=0,y=0,z=0},{x=24,y=2,z=0})
    local other = assert(plans.compose(t,plain,{road_material='cobble'}))
    for _,w in ipairs(other.writes) do assert(w.name == nil and w.param2 == nil) end
end)
test('layout failure or error falls back to all full blocks without failing the plan', function()
    local t = two_steps()
    local r = cobble_route(t,{x=0,y=0,z=0},{x=24,y=2,z=0})
    local full = assert(plans.compose(t,r,{road_material='mcl_core:cobble',shapes=false}))
    for _,fake in ipairs({{layout=function() return nil,'forced' end},
        {layout=function() error('boom') end}}) do
        plans.set_shapes_dependency(fake)
        local p = assert(plans.compose(t,r,{road_material='mcl_core:cobble'}))
        assert(#p.writes == #full.writes)
        for _,w in ipairs(p.writes) do assert(w.name == nil and w.param2 == nil) end
    end
    plans.set_shapes_dependency(shapes)
end)
test('the route tail shapes like the rest of the route', function()
    local t = fixture.rectangle(-4,30,-4,4,0)
    for x=0,30 do for z=-4,4 do t:set_column(x,z,math.floor(x/4)) end end
    local r = cobble_route(t,{x=0,y=0,z=0},{x=16,y=4,z=0})
    local p = assert(plans.compose(t,r,{road_material='mcl_core:cobble'}))
    local xs = {}
    local materials = dofile('src/road_materials.lua')
    for _,w in ipairs(p.writes) do
        if w.name and materials.kind_of(w.name) == 'full' then
            assert(materials.is_road_full(w.name) and w.param2 == 0)
        elseif w.name then
            assert(w.name == 'mcl_stairs:slab_cobble' and w.param2 == 0)
            xs[w.x] = true
        end
    end
    assert(xs[10] and xs[14], 'tail steps at x=10 and x=14 must be slabs')
end)
test('long roads wear some full writes while slabs and stairs stay cobble', function()
    local materials = dofile('src/road_materials.lua')
    local t = fixture.rectangle(-4,140,-4,4,0)
    for x=0,140 do for z=-4,4 do
        t:set_column(x,z,(x>=6 and 1 or 0)+(x>=10 and 1 or 0)+(x>=60 and 1 or 0)+(x>=64 and 1 or 0))
    end end
    local r = cobble_route(t,{x=0,y=0,z=0},{x=120,y=4,z=0})
    local p = assert(plans.compose(t,r,{road_material='mcl_core:cobble'}))
    local worn, full, shaped = 0, 0, 0
    for _,w in ipairs(p.writes) do
        if w.kind == 'road' then
            -- An unnamed road write is the cobble full block.
            if w.name == nil then full = full + 1
            elseif materials.kind_of(w.name) == 'full' then
                assert(materials.is_road_full(w.name) and w.param2 == 0)
                full = full + 1
                if w.name ~= 'mcl_core:cobble' then worn = worn + 1 end
            else
                assert(w.name == 'mcl_stairs:slab_cobble' or w.name == 'mcl_stairs:stair_cobble', w.name)
                shaped = shaped + 1
            end
        end
    end
    assert(worn > 0, 'a long road must have worn full blocks')
    assert(worn < full, 'most full blocks stay cobble')
    assert(shaped > 0, 'the stepped fixture must produce shaped writes')
end)
test('compose skins by the injected biome lookup and stays reproducible', function()
    local materials = dofile('src/road_materials.lua')
    local t = fixture.rectangle(-4,140,-4,4,0)
    for x=0,140 do for z=-4,4 do
        t:set_column(x,z,(x>=6 and 1 or 0)+(x>=10 and 1 or 0)+(x>=60 and 1 or 0)+(x>=64 and 1 or 0))
    end end
    local r = cobble_route(t,{x=0,y=0,z=0},{x=120,y=4,z=0})
    local function biome_at(x) return x < 60 and 'Swampland' or 'Plains' end
    local function cfg() return {road_material='mcl_core:cobble', biome_at=function(x,y,z) return biome_at(x) end} end
    local p = assert(plans.compose(t,r,cfg()))
    local q = assert(plans.compose(t,r,cfg()))
    assert(p.parameters.road_material == 'mcl_core:cobble')
    local mud, cobble = 0, 0
    for i,w in ipairs(p.writes) do
        assert(w.name == q.writes[i].name and w.param2 == q.writes[i].param2)
        if w.kind == 'road' then
            local f = w.name and materials.family_of(w.name)
            if f and f.id == 'mud_brick' then mud = mud + 1; assert(w.x < 70) end
            if w.x > 70 then assert(not f or f.id ~= 'mud_brick') end
            if not w.name or (f and f.id == 'cobble') then cobble = cobble + 1 end
        end
    end
    assert(mud > 0 and cobble > 0, 'both families appear')
    assert(select(1, plans.compose(t,r,{road_material='mcl_core:cobble'})))
end)
test('stair stamping writes each orientation onto unlocked road writes only', function()
    -- Stub layout: every unlocked column becomes a stair facing `facing`; locked
    -- columns stay full. The locked set comes from what compose actually passed.
    local t = two_steps()
    local r = cobble_route(t,{x=0,y=0,z=0},{x=24,y=2,z=0})
    for facing=0,3 do
        local locked = {}
        plans.set_shapes_dependency({layout=function(columns)
            local out = {}
            for i,c in ipairs(columns) do
                locked[c.x..':'..c.z] = c.locked
                if c.locked then out[i] = {x=c.x,y=c.y,z=c.z,name='mcl_core:cobble',param2=0}
                else out[i] = {x=c.x,y=c.y,z=c.z,name='mcl_stairs:stair_cobble',param2=facing} end
            end
            return out
        end})
        local p = assert(plans.compose(t,r,{road_material='mcl_core:cobble'}))
        local named = 0
        for _,w in ipairs(p.writes) do
            if w.kind == 'road' then
                if locked[w.x..':'..w.z] then assert(w.name == nil and w.param2 == nil)
                else
                    assert(w.name == 'mcl_stairs:stair_cobble' and w.param2 == facing)
                    named = named + 1
                end
            end
        end
        assert(named > 0)
    end
    plans.set_shapes_dependency(shapes)
end)
plans.set_shapes_dependency(nil)

-- Double grass and its Seasons variants are cleared as a pair, like double fern.
-- Materials come from classify, as a real snapshot would provide them.
local classify = dofile('src/surface.lua').classify
local tall_pairs = {
    {'mcl_flowers:double_fern', 'mcl_flowers:double_fern_top'},
    {'mcl_flowers:double_grass', 'mcl_flowers:double_grass_top'},
    {'seasons:double_grass_winter', 'seasons:double_grass_top_winter'},
    {'seasons:double_grass_spring', 'seasons:double_grass_top_spring'},
}
local function tall_entry(name, extra)
    local entry = {kind='replaceable', material=classify({name=name}, false).material, protected=false}
    for k, v in pairs(extra or {}) do entry[k] = v end
    return entry
end
test('double grass and Seasons variants are cleared across the planned footprint', function()
    for _, pair in ipairs(tall_pairs) do
        local t = fixture.rectangle(-2, 6, -2, 2, 0)
        t:set_column(2, 1, 2)
        t:set_node(2, 1, 3, tall_entry(pair[1]))
        t:set_node(2, 1, 4, tall_entry(pair[2]))
        t:set_node(2, 0, 1, tall_entry(pair[1]))
        t:set_node(2, 0, 2, tall_entry(pair[2]))
        local a, b = {x=0, y=0, z=0}, {x=4, y=0, z=0}
        local r = route(t, a, b)
        local p = assert(plans.compose(t, r, {road_material='cobble'}), pair[1])
        for _, pos in ipairs({{2,1,3},{2,1,4},{2,0,1},{2,0,2}}) do
            local x, z, y = pos[1], pos[2], pos[3]
            assert(lookup(p.writes, x, y, z).kind == 'air', pair[1])
        end
        local top = t.get_column(2, 1).band[2]
        top.protected = true
        local _, err = plans.compose(t, r, {road_material='cobble'})
        assert(err and err.code == 'composition_failed', pair[1] .. ' protected top')
        top.protected = false; top.kind = 'obstacle'
        _, err = plans.compose(t, r, {road_material='cobble'})
        assert(err and err.code == 'composition_failed', pair[1] .. ' obstacle top')
    end
end)

test('double plant edges require a matching, guarded top half', function()
    for _, pair in ipairs(tall_pairs) do
        local function evaluate(top)
            local t = fixture.rectangle(-5, 10, -5, 8, 0)
            t:set_node(2, 0, 3, tall_entry(pair[1]))
            t:set_node(2, 0, 4, top)
            return edges.evaluate(t, {x=0, z=0}, {i=0, j=0}, 0)
        end
        assert(evaluate(tall_entry(pair[2])).ok, pair[1])
        local mismatched = evaluate(tall_entry('mcl_flowers:tallgrass'))
        assert(not mismatched.ok and mismatched.code == 'clearance', pair[1] .. ' mismatched top')
        local obstacle = evaluate({kind='obstacle', protected=false})
        assert(not obstacle.ok and obstacle.code == 'clearance', pair[1] .. ' obstacle top')
        local protected = evaluate(tall_entry(pair[2], {protected=true}))
        assert(not protected.ok and protected.code == 'protected', pair[1] .. ' protected top')
        local unknown = evaluate(tall_entry(pair[2], {protected='unknown'}))
        assert(not unknown.ok and unknown.code == 'unknown', pair[1] .. ' unknown protection')
    end
end)
print('ok - '..count..' complete-plan tests')
