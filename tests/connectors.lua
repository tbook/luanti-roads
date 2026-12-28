local surface=dofile('src/surface.lua')
local connectors=dofile('src/connectors.lua')
local edges=dofile('src/edges.lua')
assert(edges.set_raster(dofile('src/raster.lua')))
local fixture=dofile('tests/connector_fixture.lua')
local count=0
local function test(name,fn)
    local ok,err=pcall(fn); if not ok then error(name..': '..tostring(err)) end
    count=count+1
end
local bounds={min_x=-32,max_x=47,min_y=-32,max_y=31,min_z=-32,max_z=47}
local function resolve(d,descending,width,mutate,after,lane)
    local access,overrides,feet=fixture.new(d,descending,width)
    if lane then feet.x=feet.x-lane*d.z; feet.z=feet.z+lane*d.x end
    if mutate then mutate(access,overrides) end
    local terrain=assert(surface.inspect(bounds,'alice',access))
    if after then after(access,overrides) end
    local goal={x=feet.x+d.x*20,y=descending and 1.5 or 2.5,z=feet.z+d.z*20}
    local loads=0
    local result,err=connectors.endpoints(terrain,feet,goal,access,function() loads=loads+1 end,surface,edges)
    return result,err,loads
end
test('realistic ascent and descent in cardinal directions and both widths',function()
    for _,d in ipairs({{x=1,z=0,p2=1},{x=-1,z=0,p2=3},{x=0,z=1,p2=0},{x=0,z=-1,p2=2}}) do
        for _,descending in ipairs({false,true}) do
            for _,width in ipairs({2,4}) do
                local p,err,loads=resolve(d,descending,width)
                assert(p,('%d,%d descending=%s width=%d: %s'):format(d.x,d.z,tostring(descending),width,err and err.reason or '?')); assert(loads>0)
                assert(p.start.connector.width==width and #p.start.connector.path==6)
                assert(p.start.resolved.x==p.start.connector.landing.x)
            end
        end
    end
end)
test('both middle lanes identify one maximal four-wide strip',function()
    for _,lane in ipairs({1,2}) do
        local p,err=resolve({x=1,z=0,p2=1},false,4,nil,nil,lane)
        assert(p,err and err.reason); assert(p.start.connector.width==4)
    end
end)
test('rejects altered, protected, metadata-bearing and obstructed ramp nodes',function()
    local d={x=1,z=0,p2=1}
    local cases={
        function(a,o) o['1:1:0']={name='mcl_stairs:stair_cobble',param2=20} end,
        function(a,o) o['1:1:0']={name='mcl_stairs:stair_cobble_inner',param2=1} end,
        function(a,o) o['2:2:1']={name='air',param2=0} end,
        function(a,o) o['2:3:0']={name='mcl_core:stone',param2=0} end,
        function(a,o) a.has_metadata=function(p) return p.x==1 and p.y==1 and p.z==0 end end,
        function(a,o) a.is_protected=function(p) return p.x==1 and p.y==0 and p.z==0 end end,
    }
    for _,mutate in ipairs(cases) do
        local p,err=resolve(d,false,2,mutate)
        assert(not p and err.code=='invalid_endpoint')
    end
end)
test('evicted data is loaded before raw reads and unknown data fails closed',function()
    local d={x=1,z=0,p2=1}
    local access,_,feet=fixture.new(d,false,2)
    local terrain=assert(surface.inspect(bounds,'alice',access))
    local original=access.get_node; local loaded={}; local calls=0
    access.get_node=function(p)
        local k=math.floor(p.x/16)..':'..math.floor(p.y/16)..':'..math.floor(p.z/16)
        if not loaded[k] then return nil end
        return original(p)
    end
    local function load(p)
        calls=calls+1; loaded[math.floor(p.x/16)..':'..math.floor(p.y/16)..':'..math.floor(p.z/16)]=true
    end
    local goal={x=20.75,y=2.5,z=0}
    local result=assert(connectors.endpoints(terrain,feet,goal,access,load,surface,edges))
    assert(result.start.connector and calls>0 and calls*4096<=2000000)
    loaded={}; access.get_node=function() return {name='ignore',param2=0} end
    local p,err=connectors.endpoints(terrain,feet,goal,access,load,surface,edges)
    assert(not p and err.code=='invalid_endpoint')
end)
test('tries a later landing when all headings at the first are blocked',function()
    local access,_,feet=fixture.new({x=1,z=0,p2=1},false,2)
    local terrain=assert(surface.inspect(bounds,'alice',access))
    local natural={x=20.75,y=2.5,z=0}
    for _,goal_connector in ipairs({false,true}) do
        local first_anchor
        local proxy={connector_constraints=edges.connector_constraints,evaluate=function(t,anchor,state,heading,config)
            if not first_anchor then first_anchor={x=anchor.x,z=anchor.z} end
            if anchor.x==first_anchor.x and anchor.z==first_anchor.z then
                return {ok=false,code='connector',reason='fixture blocks every heading'}
            end
            return edges.evaluate(t,anchor,state,heading,config)
        end}
        local a,b=goal_connector and natural or feet,goal_connector and feet or natural
        local p,err=connectors.endpoints(terrain,a,b,access,function() end,surface,proxy)
        assert(p,err and err.reason)
        local landing=goal_connector and p.goal.resolved or p.start.resolved
        assert(landing.x~=first_anchor.x or landing.z~=first_anchor.z)
    end
end)
test('support depth and ramp length are bounded',function()
    local d={x=1,z=0,p2=1}
    local p,err=resolve(d,false,2,function(_,o)
        for y=-31,0 do o['1:'..y..':0']={name='mcl_core:cobble',param2=0} end
    end)
    assert(not p and err.code=='invalid_endpoint')
    p,err=resolve(d,false,2,function(_,o)
        for x=4,20 do for z=0,1 do o[x..':2:'..z]={name='mcl_core:cobble',param2=0} end end
    end)
    assert(not p and err.code=='invalid_endpoint')
end)
test('connectors at both ends align a transverse lattice offset',function()
    local d={x=1,z=0,p2=1}; local rev={x=-1,z=0,p2=3}
    local _,first,a=fixture.new(d,false,2)
    local _,last,b=fixture.new(rev,false,2)
    local nodes={}
    for k,v in pairs(first) do nodes[k]=v end
    for k,v in pairs(last) do
        local x,y,z=k:match('^(-?%d+):(-?%d+):(-?%d+)$')
        nodes[(tonumber(x)+30)..':'..y..':'..(tonumber(z)+1)]=v
    end
    b.x,b.z=b.x+30,b.z+1
    local access={get_node=function(p)
        local node=nodes[p.x..':'..p.y..':'..p.z]
        local ground=(p.x<4 or p.x>26) and 0 or 2
        return node or {name=p.y<=ground and 'mcl_core:stone' or 'air',param2=0}
    end,has_metadata=function() return false end,is_protected=function() return false end,
        get_natural_light=function() return 15 end}
    local terrain=assert(surface.inspect(bounds,'alice',access))
    local p,err=connectors.endpoints(terrain,a,b,access,function() end,surface,edges)
    assert(p,err and err.reason)
    assert(p.start.connector and p.goal.connector)
    assert((p.start.resolved.x-p.goal.resolved.x)%4==0)
    assert((p.start.resolved.z-p.goal.resolved.z)%4==0)
    local planner=dofile('src/planner.lua'); assert(planner.set_edges(edges))
    local search=assert(planner.new(terrain,{start=p.start.resolved,goal=p.goal.resolved,provenance=p},
        {road_material='mcl_core:cobble'}))
    local result=search:step({max_expansions=1000})
    while result.status=='running' do result=search:step({max_expansions=1000}) end
    assert(result.status=='succeeded',result.error and result.error.reason)
    local plans=dofile('src/plans.lua'); assert(plans.set_dependencies(dofile('src/raster.lua'),edges))
    local plan,why=plans.compose(terrain,result.route,{road_material='mcl_core:cobble'})
    assert(plan,why and why.reason); assert(plan.version==2)
end)

local planner=dofile('src/planner.lua'); assert(planner.set_edges(edges))
local plans=dofile('src/plans.lua'); assert(plans.set_dependencies(dofile('src/raster.lua'),edges))
local function exit_resolve(d,kind,width,mutate,desc_mutate,target_mutate)
    local access,overrides,desc,target=fixture.exit(d,kind,width)
    if mutate then mutate(access,overrides,desc) end
    local terrain=assert(surface.inspect(bounds,'country_roads:outward',access))
    if desc_mutate then desc_mutate(desc) end
    if target_mutate then target_mutate(target) end
    local result,err=connectors.exit_endpoints(terrain,desc,target,access,function() end,surface,edges)
    return result,err,terrain,desc,target
end
test('published flat and graded exits resolve in every direction and width',function()
    for _,d in ipairs({{x=1,z=0,p2=1},{x=-1,z=0,p2=3},{x=0,z=1,p2=0},{x=0,z=-1,p2=2}}) do
        for _,kind in ipairs({'flat','down','up'}) do
            for _,width in ipairs({2,4}) do
                local p,err,_,desc=exit_resolve(d,kind,width)
                assert(p,('%d,%d %s w%d: %s'):format(d.x,d.z,kind,width,err and err.reason or '?'))
                local c=p.start.connector
                assert(c.origin=='published_exit' and c.width==width and #c.path==2*desc.length)
                assert(c.exit.exit_id=='fixture' and c.exit.api_version==1)
                assert(p.start.ground.x==0 and p.start.ground.z==0 and p.start.ground.y==desc.profile[1].y)
                assert(p.start.resolved.x==c.landing.x and p.start.requested.y==c.path[2].y)
                assert(p.goal.connector==nil and p.goal.requested.y==p.goal.ground.y+0.5)
                local along=(p.start.resolved.x*d.x+p.start.resolved.z*d.z)
                assert(along>desc.length)
                -- The road continues the strip straight: it lands on its lateral centre.
                local centre=math.floor((desc.offsets.min+desc.offsets.max)/2+0.5)
                local l=p.start.resolved
                assert(l.x*-d.z+l.z*d.x==centre,('%d,%d %s w%d lateral %d'):format(d.x,d.z,kind,width,l.x*-d.z+l.z*d.x))
                assert(along==desc.length+1)
            end
        end
    end
end)
test('published exit lands on the strip centre for the real Testlandia width-4 exit',function()
    local ox,oz=-273,2554
    local profile={{y=15,name='mcl_core:cobble',param2=0},{y=15,name='mcl_core:cobble',param2=0},
        {y=15,name='mcl_stairs:slab_cobble',param2=0},{y=14,name='mcl_core:cobble',param2=0}}
    local function node(x,y,z)
        local n=x-ox
        if n>=0 and n<4 and z>=oz and z<=oz+3 then
            local e=profile[n+1]
            if y==e.y then return {name=e.name,param2=e.param2} end
            if y<e.y then return {name='mcl_core:stone',param2=0} end
            return {name='air',param2=0}
        end
        return {name=y<=14 and 'mcl_core:stone' or 'air',param2=0}
    end
    local access={get_node=function(p) return node(p.x,p.y,p.z) end,has_metadata=function() return false end,
        is_protected=function() return false end,get_natural_light=function() return 15 end}
    local desc={api_version=1,settlement_id='auto:-1:2',exit_id='+x:-273:2554',source='street',
        direction={x=1,z=0},anchor={x=ox,y=15,z=oz},offsets={min=0,max=3},length=4,profile=profile}
    local terrain=assert(surface.inspect({min_x=-288,max_x=-177,min_y=0,max_y=31,min_z=2544,max_z=2575},'country_roads:outward',access))
    local p,err=connectors.exit_endpoints(terrain,desc,{x=ox+80,z=oz+2},access,function() end,surface,edges)
    assert(p,err and err.reason)
    -- Not the old edge-relative z=2551; the policy's nominal landing is (-268,2556).
    assert(p.start.resolved.x==-268 and p.start.resolved.z==2556,p.start.resolved.x..','..p.start.resolved.z)
end)
test('published exit plans, composes and preserves approach nodes',function()
    local build=dofile('src/build.lua')
    for _,kind in ipairs({'flat','down','up'}) do
        local d={x=0,z=-1,p2=2}
        local p,err,terrain,desc,target=exit_resolve(d,kind,2)
        assert(p,err and err.reason)
        local search=assert(planner.new(terrain,{start=p.start.resolved,goal=p.goal.resolved,provenance=p},
            {road_material='mcl_core:cobble'}))
        local result=search:step({max_expansions=1000})
        while result.status=='running' do result=search:step({max_expansions=1000}) end
        assert(result.status=='succeeded',result.error and result.error.reason)
        local plan,why=plans.compose(terrain,result.route,{road_material='mcl_core:cobble'})
        assert(plan,why and why.reason); assert(plan.version==2 and plan.connector_version==1)
        local preserved={}
        for _,n in ipairs(plan.endpoints.start.connector.preserved) do preserved[n.x..':'..n.y..':'..n.z]=n end
        local exact=0
        for _,w in ipairs(plan.writes) do assert(not preserved[w.x..':'..w.y..':'..w.z]) end
        for _,n in pairs(preserved) do
            if n.name==desc.profile[1].name or n.name=='mcl_stairs:slab_cobble' then exact=exact+1 end
        end
        assert(exact>0)
        -- The builder accepts the current world and refuses a changed exit with zero writes.
        local function run(changed)
            local writes,queue={},{}
            local access=select(1,fixture.exit(d,kind,2))
            local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
                load=function() end,classify=surface.classify,has_timer=function() return false end,
                access={get_node=function(q)
                    if changed and q.x==0 and q.z==-1 then return {name='mcl_core:stone',param2=0} end
                    return access.get_node(q)
                end,has_metadata=function() return false end,is_protected=function() return false end},
                write=function(q,node) writes[#writes+1]=q end}
            local outcome
            assert(build.new(plan,ops,function(e) outcome=e or 'ok' end))
            while #queue>0 do table.remove(queue,1)() end
            return outcome,writes
        end
        local ok_outcome,w=run(false); assert(ok_outcome=='ok' and #w>0,type(ok_outcome)=='table' and ok_outcome.reason or '')
        local stale,none=run(true); assert(type(stale)=='table' and stale.code=='stale_plan' and #none==0)
    end
end)
test('coarse dirt at connector landing and as filler survives survey, planning and build checks',function()
    local build=dofile('src/build.lua')
    local d={x=1,z=0,p2=1}
    local access,_,desc=fixture.exit(d,'flat',2)
    local original=access.get_node
    access.get_node=function(p)
        local node=original(p)
        -- The exposed terrain after the ramp is coarse dirt, including the
        -- connector landing and route support beneath its surface.
        if p.x>=7 and p.x<=26 and node.name=='mcl_core:stone' then
            return {name='mcl_core:coarse_dirt',param2=0}
        end
        return node
    end
    local terrain=assert(surface.inspect(bounds,'country_roads:outward',access))
    local result,err=connectors.exit_endpoints(terrain,desc,{x=26,z=0},access,function() end,surface,edges)
    assert(result,err and err.reason)
    assert(result.start.resolved.x==7 and terrain.get_column(7,0).material=='mcl_core:coarse_dirt')
    assert(terrain.get_column(7,0).band[-1].material=='mcl_core:coarse_dirt')
    local search=assert(planner.new(terrain,{start=result.start.resolved,goal=result.goal.resolved,provenance=result},
        {road_material='mcl_core:cobble'}))
    local found=search:step({max_expansions=1000})
    while found.status=='running' do found=search:step({max_expansions=1000}) end
    assert(found.status=='succeeded',found.error and found.error.reason)
    local plan=assert(plans.compose(terrain,found.route,{road_material='mcl_core:cobble'}))
    local queue,writes={},{}
    local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
        load=function() end,classify=surface.classify,has_timer=function() return false end,
        access=access,write=function(p,node) writes[#writes+1]={pos=p,node=node} end}
    local outcome
    assert(build.new(plan,ops,function(e) outcome=e or 'ok' end))
    while #queue>0 do table.remove(queue,1)() end
    assert(outcome=='ok' and #writes>0)
    for _,bad in ipairs({
        function(a) a.has_metadata=function(p) return a.get_node(p).name=='mcl_core:coarse_dirt' end end,
        function(a) a.is_protected=function(p) return a.get_node(p).name=='mcl_core:coarse_dirt' end end,
        function(a) local get=a.get_node; a.get_node=function(p)
            if p.x>=7 and p.x<=26 then return nil end
            return get(p)
        end end,
    }) do
        local changed=select(1,fixture.exit(d,'flat',2)); local get=changed.get_node
        changed.get_node=function(p)
            local n=get(p)
            if p.x>=7 and p.x<=26 and n.name=='mcl_core:stone' then return {name='mcl_core:coarse_dirt'} end
            return n
        end
        bad(changed)
        local snapshot=assert(surface.inspect(bounds,'country_roads:outward',changed))
        local rejected=connectors.exit_endpoints(snapshot,desc,{x=26,z=0},changed,function() end,surface,edges)
        assert(not rejected)
    end
end)
test('Testlandia west gate descending -x coarse-dirt regression and build revalidation',function()
    local build=dofile('src/build.lua')
    local ox,oz=5574,2402
    local d={x=-1,z=0,p2=3}
    local profile={}
    for row=0,4 do
        profile[#profile+1]={y=26-row,name='mcl_stairs:stair_cobble',param2=1}
    end
    local local_access,_,local_desc=fixture.exit(d,nil,2,{profile=profile,ground=function() return 21 end})
    local get_local=local_access.get_node
    local access={}
    function access.get_node(p)
        local local_pos={x=p.x-ox,y=p.y,z=p.z-oz}
        local node=get_local(local_pos)
        -- The reported grassy seam covers coarse dirt filler; the landing and
        -- outward road bed have the same two-node soil profile.
        if local_pos.x<=-5 and local_pos.x>=-25 and node.name=='mcl_core:stone' then
            return {name=p.y==21 and 'mcl_core:dirt_with_grass' or 'mcl_core:coarse_dirt',param2=0}
        end
        return node
    end
    access.has_metadata=function() return false end
    access.is_protected=function() return false end
    access.get_natural_light=function() return 15 end
    local desc={api_version=local_desc.api_version,settlement_id='auto:5:2',exit_id='-x:5574:2402',
        source='street',direction=d,anchor={x=ox,y=profile[1].y,z=oz},offsets={min=0,max=1},
        length=#profile,profile=profile}
    local testlandia_bounds={min_x=5536,max_x=5599,min_y=16,max_y=31,min_z=2384,max_z=2431}
    local terrain=assert(surface.inspect(testlandia_bounds,'country_roads:outward',access))
    local target={x=ox-25,z=oz}
    local result,err=connectors.exit_endpoints(terrain,desc,target,access,function() end,surface,edges)
    assert(result,err and err.reason)
    assert(result.start.ground.x==ox and result.start.ground.z==oz)
    assert(#result.start.connector.path==10 and result.start.resolved.x<ox)
    assert(terrain.get_column(result.start.resolved.x,result.start.resolved.z).material=='mcl_core:dirt_with_grass')
    assert(terrain.get_column(result.start.resolved.x,result.start.resolved.z).band[-1].material=='mcl_core:coarse_dirt')

    -- Counterfactual with the issue's former classifier: the same gate has no
    -- supported connector because coarse dirt below its stairs is an obstacle.
    local old_surface={ground=surface.ground,classify=function(node,metadata)
        if node and node.name=='mcl_core:coarse_dirt' and not metadata then
            return {kind='obstacle',material=node.name}
        end
        return surface.classify(node,metadata)
    end}
    local old_terrain=assert(surface.inspect(testlandia_bounds,'country_roads:outward',access,old_surface.classify))
    local rejected=connectors.exit_endpoints(old_terrain,desc,target,access,function() end,old_surface,edges)
    assert(not rejected,'counterfactual coarse-dirt obstacle unexpectedly attached')

    local search=assert(planner.new(terrain,{start=result.start.resolved,goal=result.goal.resolved,provenance=result},
        {road_material='mcl_core:cobble'}))
    local found=search:step({max_expansions=1000})
    while found.status=='running' do found=search:step({max_expansions=1000}) end
    assert(found.status=='succeeded',found.error and found.error.reason)
    local plan=assert(plans.compose(terrain,found.route,{road_material='mcl_core:cobble'}))
    local function build_with(changed)
        local queue,writes={},{}
        local current={get_node=access.get_node,has_metadata=access.has_metadata,is_protected=access.is_protected}
        if changed then changed(current) end
        local outcome
        local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
            load=function() end,classify=surface.classify,has_timer=function() return false end,
            access=current,write=function(p,node) writes[#writes+1]={pos=p,node=node} end}
        assert(build.new(plan,ops,function(e) outcome=e or 'ok' end))
        while #queue>0 do table.remove(queue,1)() end
        return outcome,writes
    end
    local outcome,writes=build_with()
    assert(outcome=='ok' and #writes>0)
    local coarse_expectation
    for _,e in ipairs(plan.expectations) do
        if e.material=='mcl_core:coarse_dirt' then coarse_expectation=e; break end
    end
    assert(coarse_expectation,'plan did not capture coarse-dirt expectations')
    for _,change in ipairs({
        function(current) current.has_metadata=function(p)
            return p.x==coarse_expectation.x and p.y==coarse_expectation.y and p.z==coarse_expectation.z
        end end,
        function(current) current.is_protected=function(p)
            return p.x==coarse_expectation.x and p.y==coarse_expectation.y and p.z==coarse_expectation.z
        end end,
        function(current) current.get_node=function(p)
            if p.x==coarse_expectation.x and p.y==coarse_expectation.y and p.z==coarse_expectation.z then return nil end
            return access.get_node(p)
        end end,
    }) do
        local stale,none=build_with(change)
        assert(type(stale)=='table' and stale.code=='stale_plan' and #none==0)
    end
end)
test('published exit rejects changed, unsupported, blocked and exposed nodes',function()
    local d={x=1,z=0,p2=1}
    local cases={
        function(a,o) o['2:1:0']={name='mcl_core:cobble',param2=3} end,
        function(a,o) o['1:1:1']={name='mcl_core:stone',param2=0} end,
        function(a,o) o['3:3:1']={name='mcl_core:stone',param2=0} end,
        function(a,o) a.has_metadata=function(p) return p.x==2 and p.y==1 and p.z==0 end end,
        function(a,o) a.is_protected=function(p) return p.x==2 and p.y==0 and p.z==1 end end,
        function(a,o) a.get_natural_light=function(p) return p.x==4 and 0 or 15 end end,
        function(a,o) for y=-31,0 do o['3:'..y..':0']={name='mcl_core:cobble',param2=0} end end,
    }
    for i,mutate in ipairs(cases) do
        local p,err=exit_resolve(d,'flat',2,mutate)
        assert(not p and err.code=='invalid_endpoint',i)
    end
    -- profile vocabulary and shape violations
    local p,err=exit_resolve(d,'flat',2,nil,function(desc) desc.profile[2].y=3 end)
    assert(not p and err.code=='invalid_endpoint')
    p,err=exit_resolve(d,'flat',2,nil,function(desc) desc.offsets.max=2 end)
    assert(not p and err.code=='invalid_endpoint')
    p,err=exit_resolve(d,'flat',2,nil,function(desc) desc.direction={x=1,z=1} end)
    assert(not p and err.code=='invalid_endpoint')
end)
test('published exit accepts lateral neighbour cobble that a player selection rejects',function()
    local function neighbour(a,o) for n=0,5 do o[n..':1:2']={name='mcl_core:cobble',param2=0} end end
    local p,err=exit_resolve({x=1,z=0,p2=1},'flat',2,neighbour)
    assert(p,err and err.reason)
    local access,overrides,feet=fixture.new({x=1,z=0,p2=1},false,2)
    for n=-16,6 do overrides[n..':1:2']={name='mcl_stairs:stair_cobble',param2=1} end
    overrides['1:1:2']={name='mcl_stairs:stair_cobble',param2=1}
    local terrain=assert(surface.inspect(bounds,'alice',access))
    local r,e=connectors.endpoints(terrain,feet,{x=20.75,y=2.5,z=0},access,function() end,surface,edges)
    assert(not r and e.code=='invalid_endpoint')
end)
test('published exit accepts explicit coarse-dirt support and grass-path approach with safety checks',function()
    local function prepare(extra)
        local access,overrides,desc,target=fixture.exit({x=1,z=0,p2=1},'flat',2)
        local get=access.get_node
        access.get_node=function(p)
            local node=get(p)
            if node.name=='mcl_core:stone' then
                return {name=p.x>=6 and 'mcl_core:grass_path' or 'mcl_core:coarse_dirt',param2=0}
            end
            return node
        end
        if extra then extra(access) end
        local terrain=assert(surface.inspect(bounds,'country_roads:outward',access))
        local result,err=connectors.exit_endpoints(terrain,desc,target,access,function() end,surface,edges)
        return result,err
    end
    local result,err=prepare()
    assert(result,err and err.reason)
    local support=result.start.ground
    local function support_node(p) return p.x==support.x and p.y==support.y-1 and p.z==support.z end
    result,err=prepare(function(access)
        access.has_metadata=function(p) return support_node(p) end
    end)
    assert(not result and err.code=='invalid_endpoint','metadata-bearing natural support was accepted')
    result,err=prepare(function(access)
        access.is_protected=function(p) return support_node(p) end
    end)
    assert(not result and err.code=='invalid_endpoint','protected natural support was accepted')
    result,err=prepare(function(access)
        access.has_metadata=function(p) return p.x==6 and p.y==1 and p.z==0 end
    end)
    assert(not result and err.code=='invalid_endpoint','metadata-bearing grass path was accepted')
    result,err=prepare(function(access)
        access.is_protected=function(p) return p.x==6 and p.y==1 and p.z==0 end
    end)
    assert(not result and err.code=='invalid_endpoint','protected grass path was accepted')
end)
test('published exit targets are bounded and kept outside the source footprint',function()
    local p,err=exit_resolve({x=1,z=0,p2=1},'flat',2,nil,nil,function(t) t.x=300 end)
    assert(not p and err.code=='invalid_endpoint')
    p,err=exit_resolve({x=1,z=0,p2=1},'flat',2,nil,function(desc) desc.footprint={{x1=10,z1=-10,x2=40,z2=10}} end)
    assert(not p and err.reason:find('inside source settlement'))
    p,err=exit_resolve({x=1,z=0,p2=1},'flat',2,nil,nil,function(t) t.x=1.5 end)
    assert(not p and err.code=='invalid_endpoint')
    -- A water target cannot be a goal.
    p,err=exit_resolve({x=1,z=0,p2=1},'flat',2,function(a)
        local g=a.get_node
        a.get_node=function(q) if q.x>=24 and q.y>=1 and q.y<=1 then return {name='mcl_core:water_source',param2=0} end return g(q) end
    end)
    assert(not p and err.code=='invalid_endpoint')
end)

-- Graded exits from the first engine playtest (issue #69): terrain keeps
-- sloping past the seam instead of providing a flat pad at the exit height.
local tall={min_x=-48,max_x=47,min_y=-8,max_y=48,min_z=-48,max_z=47}
local function sloped(spec,mutate,target_mutate)
    local access,overrides,desc,target=fixture.exit(spec.direction,nil,spec.width,spec.opts)
    if mutate then mutate(access,overrides,desc) end
    local terrain=assert(surface.inspect(tall,'country_roads:outward',access))
    if target_mutate then target_mutate(target) end
    local result,err=connectors.exit_endpoints(terrain,desc,target,access,function() end,surface,edges)
    return result,err,terrain,desc,target,access
end
local function with_ground(spec,ground,profile)
    local opts={profile=profile or spec.opts.profile,ground=ground}
    return {direction=spec.direction,width=spec.width,opts=opts}
end
local function offset_ground(spec,n0,l0,delta)
    local base=spec.opts.ground
    return function(n,l) return base(n,l)+((n==n0 and l==l0) and delta or 0) end
end
local function world_of(spec,n,l)
    local d=spec.direction
    return n*d.x+l*-d.z,n*d.z+l*d.x
end
local function surface_columns(c)
    local columns={}
    for _,p in ipairs(c.transition.surfaces) do columns[p.x..':'..p.z]=p end
    return columns
end
-- Count transition columns whose natural ground is above (cut) or below (fill) the flat surface.
local function earthwork(terrain,c)
    local cut,fill=0,0
    for _,p in ipairs(c.transition.surfaces) do
        local g=terrain.get_column(p.x,p.z).ground_y
        assert(math.abs(g-p.y)<=1 and p.y==c.landing.y)
        if g>p.y then cut=cut+1 elseif g<p.y then fill=fill+1 end
    end
    return cut,fill
end
test('graded exits whose terrain keeps sloping resolve to flat landings with one-node earthwork',function()
    for name,spec in pairs({continues=fixture.slope_continues,across=fixture.slope_across}) do
        local p,err,terrain,desc=sloped(spec)
        assert(p,name..': '..(err and err.reason or '?'))
        local c=p.start.connector
        assert(c.origin=='published_exit' and c.width==spec.width and c.landing.y==p.start.resolved.y)
        local cut,fill=earthwork(terrain,c)
        assert(cut+fill>0,name..' needs earthwork')
        -- Every written pad node is air above or road at the landing height; fill columns are never written deeper.
        for _,w in ipairs(c.transition.writes) do
            assert((w.kind=='road' and w.y==c.landing.y) or (w.kind=='air' and w.y>c.landing.y),name)
        end
        -- The planner enters the landing and the composer renders the cap and transition.
        local search=assert(planner.new(terrain,{start=p.start.resolved,goal=p.goal.resolved,provenance=p},
            {road_material='mcl_core:cobble'}))
        local result=search:step({max_expansions=2000})
        while result.status=='running' do result=search:step({max_expansions=2000}) end
        assert(result.status=='succeeded',name..': '..tostring(result.error and result.error.reason))
        local plan,why=plans.compose(terrain,result.route,{road_material='mcl_core:cobble'})
        assert(plan,name..': '..tostring(why and why.reason)); assert(plan.version==2)
    end
end)
test('graded exit with a cut and a fill column is built, with the cut cleared and the fill laid',function()
    local build=dofile('src/build.lua')
    -- Seam row 24 over a landing at 23 is a cut; a hollow in the landing cap is a fill.
    local spec=fixture.slope_continues
    spec=with_ground(spec,offset_ground(spec,7,3,-1))
    local p,err,terrain,desc,_,access=sloped(spec)
    assert(p,err and err.reason)
    local c=p.start.connector
    local cut,fill=earthwork(terrain,c); assert(cut>=1 and fill>=1,cut..','..fill)
    local search=assert(planner.new(terrain,{start=p.start.resolved,goal=p.goal.resolved,provenance=p},
        {road_material='mcl_core:cobble'}))
    local result=search:step({max_expansions=2000})
    while result.status=='running' do result=search:step({max_expansions=2000}) end
    local plan=assert(plans.compose(terrain,result.route,{road_material='mcl_core:cobble'}))
    local written,queue={},{}
    local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,load=function() end,
        classify=surface.classify,has_timer=function() return false end,access=access,
        write=function(q,node) written[q.x..':'..q.y..':'..q.z]=node.name end}
    local outcome
    assert(build.new(plan,ops,function(e) outcome=e or 'ok' end))
    while #queue>0 do table.remove(queue,1)() end
    assert(outcome=='ok',type(outcome)=='table' and outcome.reason or tostring(outcome))
    local saw_cut,saw_fill=false,false
    for _,q in ipairs(c.transition.surfaces) do
        local g=terrain.get_column(q.x,q.z).ground_y
        assert(written[q.x..':'..q.y..':'..q.z]=='mcl_core:cobble' or g==q.y+1,q.x..','..q.z)
        if g>q.y then
            saw_cut=true; assert(written[q.x..':'..g..':'..q.z]=='air')
        elseif g<q.y then
            saw_fill=true; assert(written[q.x..':'..q.y..':'..q.z]=='mcl_core:cobble')
        end
    end
    assert(saw_cut and saw_fill)
    for _,n in ipairs(c.preserved) do assert(not written[n.x..':'..n.y..':'..n.z]) end
end)
test('graded exits still reject a column more than one node off, a larger seam step and unusable columns',function()
    local function rejected(spec,mutate)
        local p,err=sloped(spec,mutate)
        assert(not p and err.code=='invalid_endpoint' and err.reason:find('no natural landing fits',1,true),
            err and err.reason or 'accepted')
    end
    for _,spec in ipairs({fixture.slope_continues,fixture.slope_across}) do
        local L=#spec.opts.profile
        -- Every landing's strip crosses the seam row, so one column more than one node off the landing blocks them all.
        for _,delta in ipairs({3,-3}) do
            rejected(with_ground(spec,offset_ground(spec,L,1,delta)))
        end
        -- Unusable seam-row columns: water over the ground, an occupied structure column.
        for _,name in ipairs({'mcl_core:water_source','mcl_chests:chest'}) do
            rejected(spec,function(access)
                local x,z=world_of(spec,L,1)
                local get=access.get_node
                local top=spec.opts.ground(L,1)
                access.get_node=function(q)
                    if q.x==x and q.z==z and q.y==top+1 then return {name=name,param2=0} end
                    return get(q)
                end
            end)
        end
    end
    for _,spec in ipairs({fixture.slope_continues,fixture.slope_across}) do
        -- Unknown protection status in a seam-row column fails closed.
        rejected(spec,function(access)
            local x,z=world_of(spec,#spec.opts.profile,1)
            access.is_protected=function(q) if q.x==x and q.z==z then return nil end return false end
        end)
    end
    -- A seam step of one and a half blocks: a slab-ended exit (surface 25) over flat ground at 23.
    local slab_end=with_ground(fixture.slope_continues,function() return 23 end,
        {{y=26,name='mcl_stairs:slab_cobble',param2=0},{y=25,name='mcl_core:cobble',param2=0},
         {y=25,name='mcl_core:cobble',param2=0},{y=25,name='mcl_stairs:slab_cobble',param2=0},
         {y=25,name='mcl_stairs:slab_cobble',param2=0}})
    rejected(slab_end)
    -- Half a block lower at the seam resolves.
    slab_end.opts.ground=function() return 24 end
    assert(sloped(slab_end))
end)
test('published exit departure pairs only the exit heading +-45 degrees',function()
    local access,_,desc,target=fixture.exit({x=1,z=0,p2=1},'flat',2)
    local terrain=assert(surface.inspect(bounds,'country_roads:outward',access))
    -- Heading 0 is the exit heading for an east-facing exit; 2 and 6 are sideways.
    local function departs(allowed)
        local proxy={connector_constraints=edges.connector_constraints,evaluate=function(t,anchor,state,heading,config)
            if state.heading==nil and not allowed[heading] then return {ok=false,code='connector',reason='only selected departures'} end
            return edges.evaluate(t,anchor,state,heading,config)
        end}
        return connectors.exit_endpoints(terrain,desc,target,access,function() end,surface,proxy)
    end
    assert(not departs({[2]=true,[6]=true}),'sideways-only departure was paired')
    assert(departs({[0]=true}),'straight departure refused')
    assert(departs({[1]=true}),'+45 departure refused')
    assert(departs({[7]=true}),'-45 departure refused')
end)
test('published exit route leaves the root only within the exit heading +-45 degrees',function()
    local p,err,terrain=exit_resolve({x=0,z=-1,p2=2},'flat',2)
    assert(p,err and err.reason)
    local tried={}
    local proxy={connector_constraints=edges.connector_constraints,evaluate=function(t,anchor,state,heading,config)
        if state.heading==nil then tried[#tried+1]=heading end
        return edges.evaluate(t,anchor,state,heading,config)
    end}
    -- Restore the real edge module even when the search fails, so later suites are unaffected.
    assert(planner.set_edges(proxy))
    local ok,result=pcall(function()
        local search=assert(planner.new(terrain,{start=p.start.resolved,goal=p.goal.resolved,provenance=p},
            {road_material='mcl_core:cobble'}))
        local r=search:step({max_expansions=1000})
        while r.status=='running' do r=search:step({max_expansions=1000}) end
        return r
    end)
    assert(planner.set_edges(edges))
    assert(ok,result)
    assert(result.status=='succeeded',result.error and result.error.reason)
    -- Heading 6 is the exit heading for a south-facing exit: only 5, 6 and 7 may leave it.
    assert(#tried==3,'root tried '..#tried..' headings')
    for _,h in ipairs(tried) do assert(h==5 or h==6 or h==7,'root tried heading '..h) end
    local first=result.route.headings[1]
    assert(first==5 or first==6 or first==7,'first edge heading '..tostring(first))
end)
-- Towns exclusions report their columns as structures; the no-landing text must say so.
test('no-landing errors name a blocking Towns exclusion and keep terrain detail otherwise',function()
    local towns=dofile('src/towns_adapter.lua')
    local spec=fixture.slope_continues
    local L=#spec.opts.profile
    local function rect_of(n1,n2,l1,l2)
        local r={x1=math.huge,z1=math.huge,x2=-math.huge,z2=-math.huge}
        for n=n1,n2 do for l=l1,l2 do
            local x,z=world_of(spec,n,l)
            r.x1,r.z1=math.min(r.x1,x),math.min(r.z1,z); r.x2,r.z2=math.max(r.x2,x),math.max(r.z2,z)
        end end
        return r
    end
    local function excluded(rects)
        local access,_,desc,target=fixture.exit(spec.direction,nil,spec.width,spec.opts)
        local terrain=assert(surface.inspect(tall,'country_roads:outward',access))
        local wrapped=towns.wrap_terrain(terrain,rects)
        local p,err=connectors.exit_endpoints(wrapped,desc,target,access,function() end,surface,edges)
        return p,err,desc
    end
    -- (1) An exclusion covering the seam row blocks every landing.
    local p,err,desc=excluded({rect_of(L,L,0,1)})
    assert(not p and err.code=='invalid_endpoint',err and err.reason or 'accepted')
    assert(err.reason==('no natural landing fits the exit: a Towns exclusion covers its seam row (settlement %s, exit %s)'):format(
        tostring(desc.settlement_id),tostring(desc.exit_id)),err.reason)
    -- (2) A clear seam row with an exclusion over the landing area beyond it.
    p,err,desc=excluded({rect_of(L+1,L+8,-3,3)})
    assert(not p and err.code=='invalid_endpoint',err and err.reason or 'accepted')
    assert(err.reason==('no natural landing fits the exit: a Towns exclusion covers part of the landing area beyond its seam row (settlement %s, exit %s)'):format(
        tostring(desc.settlement_id),tostring(desc.exit_id)),err.reason)
    -- (3) A genuine terrain mismatch keeps the unchanged detail and never mentions exclusions.
    local mismatch=with_ground(spec,offset_ground(spec,L,1,3))
    p,err=sloped(mismatch)
    assert(not p and err.code=='invalid_endpoint' and err.reason:find('no natural landing fits the exit: it ends at surface height',1,true),
        err and err.reason or 'accepted')
    assert(err.reason:find('seam row ground heights',1,true) and not err.reason:find('Towns exclusion',1,true),err.reason)
    -- The same exit with no exclusion at all is still accepted.
    assert(sloped(spec))
end)
test('inspect_published_exit: a road exit accepts worn full blocks, a settlement exit does not',function()
    local function env(access) return {access=access,load=function() end,classify=surface.classify,owner='country_roads:growth'} end
    -- Road exit (our own road): a mossy cobble block stands in its cobble profile.
    local access,overrides,desc=fixture.exit({x=1,z=0,p2=1},'flat',2)
    desc.kind='road'
    assert(connectors.inspect_published_exit(desc,env(access)),'the untouched road exit inspects')
    overrides['2:1:0']={name='mcl_core:mossycobble',param2=0}
    local ok,err=connectors.inspect_published_exit(desc,env(access))
    assert(ok,tostring(err and err.reason))
    -- Settlement exit (no kind): the same worn block is a changed published node.
    access,overrides,desc=fixture.exit({x=1,z=0,p2=1},'flat',2)
    overrides['2:1:0']={name='mcl_core:mossycobble',param2=0}
    ok,err=connectors.inspect_published_exit(desc,env(access))
    assert(not ok and err.reason=='published exit node changed',tostring(err and err.reason))
end)
-- Seeded exit targets under trees (#242). The target column sits at x=26 (flat
-- exit, width 2, seam y=1) so its surface is y=1 and the tree nodes start at y=2.
local function seeded_target(mutate)
    return exit_resolve({x=1,z=0,p2=1},'flat',2,function(access,overrides)
        if mutate then mutate(overrides) end
    end)
end
test('seeded exit targets under leaves, a trunk and a tall canopy resolve',function()
    local leaves={name='mcl_core:leaves',param2=0}
    local tree={name='mcl_core:tree',param2=0}
    local cases={
        leaves={{'26:2:0',leaves}},
        trunk={{'26:2:0',tree},{'26:3:0',tree}},
        canopy={{'26:2:0',leaves},{'26:3:0',leaves},{'26:4:0',leaves},{'26:5:0',leaves},{'26:6:0',leaves}},
    }
    for name,nodes in pairs(cases) do
        local p,err=seeded_target(function(o) for _,n in ipairs(nodes) do o[n[1]]=n[2] end end)
        assert(p,name..': '..(err and err.reason or '?'))
        assert(p.goal.ground.y==1)
    end
end)
test('a seeded exit target under a trunk is cleared at the finished road end',function()
    local p,err,terrain,_,target=seeded_target(function(o)
        o['26:2:0']={name='mcl_core:tree',param2=0}; o['26:3:0']={name='mcl_core:tree',param2=0}
    end)
    assert(p,err and err.reason)
    local search=assert(planner.new(terrain,{start=p.start.resolved,goal=p.goal.resolved,provenance=p},
        {road_material='mcl_core:cobble'}))
    local result=search:step({max_expansions=1000})
    while result.status=='running' do result=search:step({max_expansions=1000}) end
    assert(result.status=='succeeded',result.error and result.error.reason)
    local plan,why=plans.compose(terrain,result.route,{road_material='mcl_core:cobble'})
    assert(plan,why and why.reason)
    local cleared={}
    for _,w in ipairs(plan.writes) do
        if w.x==26 and w.z==0 and w.y>=2 and w.y<=4 and w.kind=='air' then cleared[w.y]=true end
    end
    assert(cleared[2] and cleared[3],'trunk not cleared at the road end')
end)
test('seeded exit targets still reject water, structures and unknown ground',function()
    local cases={
        water={'26:2:0',{name='mcl_core:water_source',param2=0}},
        structure={'26:2:0',{name='mcl_core:glass',param2=0}},
        unknown={'26:2:0',{name='ignore',param2=0}},
    }
    for name,c in pairs(cases) do
        local p=seeded_target(function(o) o[c[1]]=c[2] end)
        assert(not p,name..' target unexpectedly accepted')
    end
end)
print('ok - '..count..' connector inspection tests')
