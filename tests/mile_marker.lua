-- SPDX-License-Identifier: GPL-3.0-or-later
-- Mile markers: one wall post beside the middle of a plain growth leg.
local raster=dofile('src/raster.lua')
local seam=dofile('src/seam.lua')
local classify=dofile('src/surface.lua').classify
local edges=dofile('src/edges.lua')
local planner=dofile('src/planner.lua')
local plans=dofile('src/plans.lua')
local build=dofile('src/build.lua')
local fixture=dofile('tests/terrain.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster,edges))
planner.set_seam_dependencies(seam,raster); plans.set_seam_dependency(seam); build.set_seam_dependencies(seam,raster)
local NODE='mcl_walls:diorite_0'
local function key(p) return p.x..':'..p.y..':'..p.z end
local count=0
local function test(name,f) local ok,err=pcall(f); if not ok then error(name..': '..tostring(err)) end count=count+1 end

-- A built three-edge road ending at c, with its derived seam.
local a,b,c={x=0,y=0,z=0},{x=4,y=0,z=0},{x=8,y=0,z=0}
local surfaces=assert(raster.join(assert(raster.segment(a,b)),assert(raster.segment(b,c)))).columns
local source={centerline={a,b,c},headings={0,0},expectations={},writes={}}
local snapshot={}
for _,p in ipairs(surfaces) do
    for y=-1,3 do
        source.expectations[#source.expectations+1]={x=p.x,y=y,z=p.z,kind=y<=0 and 'natural' or 'air',
            material=y<=0 and 'mcl_core:stone' or nil,protected=false}
        snapshot[#snapshot+1]={x=p.x,y=y,z=p.z,name=y<=0 and 'mcl_core:stone' or 'air',param2=0,
            has_metadata=false,protected=false,has_timer=false}
        if y==0 then source.writes[#source.writes+1]={x=p.x,y=y,z=p.z,kind='road'} end
    end
end
local patch=assert(seam.derive(raster,source,surfaces,snapshot,classify))
local raw={}
for _,p in ipairs(patch.preserved) do raw[key(p)]={name=p.name,param2=p.param2} end
local function world()
    local t=fixture.rectangle(-4,60,-12,12,0); t.owner='alice'
    for _,col in pairs(t.columns) do
        col.material='mcl_core:stone'
        for _,e in pairs(col.band) do if e.kind=='natural' then e.material='mcl_core:stone' end end
    end
    for _,p in ipairs(patch.surfaces) do t:set_node(p.x,p.z,p.y,{kind='natural',material='mcl_core:cobble',protected=false}) end
    return t
end
local access={get_node=function(p) return raw[key(p)] or {name=p.y<=0 and 'mcl_core:stone' or 'air',param2=0} end,
    has_metadata=function() return false end,is_protected=function() return false end}
local function timer() return false end
local function compose(t,goal,node)
    local req={start=c,goal=goal,start_heading=0,start_seam=patch,provenance={
        start={origin='growth_seam',requested={x=8,y=0.5,z=0},ground={x=8,y=0,z=0},resolved=c},
        goal={requested={x=goal.x,y=0.5,z=goal.z},ground=goal,resolved=goal}}}
    local config={road_material='mcl_core:cobble',seam_access=access,seam_has_timer=timer,marker_node=node}
    local s=assert(planner.new(t,req,config))
    local r=s:step({max_expansions=2000})
    while r.status=='running' do r=s:step({max_expansions=2000}) end
    assert(r.status=='succeeded')
    return plans.compose(t,r.route,config)
end
local function marker_plan(t,node) local p,why=compose(t,{x=40,y=0,z=0},node==nil and NODE or node or nil); assert(p,why and why.reason); return p end

test('a straight eastbound leg gets a marker on its right (south) side, clear of the road', function()
    local p=marker_plan(world())
    local m=assert(p.marker)
    assert(m.name==NODE and m.y==1 and m.z<0,'right of east is south (-z)')
    assert(m.x>=8 and m.x<=40)
    for _,w in ipairs(p.writes) do assert(w.x~=m.x or w.z~=m.z) end
    for _,w in ipairs(p.writes) do assert(w.kind~='wall') end
    assert(math.abs(m.z)>=3,'one node clear of the 3-wide strip')
    assert(p.version==3)
end)
test('no marker without a configured node', function()
    local p=marker_plan(world(),false)
    assert(p.marker==nil)
end)
test('direction of travel decides the side, including diagonals', function()
    local t=fixture.rectangle(-80,80,-80,80,0); t.owner='alice'
    local function leg(headings,from)
        local cl={from}
        local d={{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
        for i,h in ipairs(headings) do cl[i+1]={x=cl[i].x+4*d[h+1][1],y=0,z=cl[i].z+4*d[h+1][2]} end
        return {centerline=cl,headings=headings}
    end
    local function surf(r)
        local s={}
        for i=1,#r.headings do
            for _,p in ipairs(assert(raster.segment(r.centerline[i],r.centerline[i+1])).columns) do s[p.x..':'..p.z]=p end
        end
        return s
    end
    -- heading -> sign of (marker offset . right vector) must be positive.
    local right={[0]={0,-1},[1]={1,-1},[2]={1,0},[3]={1,1},[4]={0,1},[5]={-1,1},[6]={-1,0},[7]={-1,-1}}
    for h=0,7 do
        local r=leg({h,h,h,h,h,h},{x=0,y=0,z=0})
        local m=assert(plans.marker(t,r,surf(r),nil,NODE),'heading '..h)
        local mid=r.centerline[math.floor((#r.centerline+1)/2)]
        assert((m.x-mid.x)*right[h][1]+(m.z-mid.z)*right[h][2]>0,'heading '..h..' not on the right')
        assert(surf(r)[m.x..':'..m.z]==nil)
    end
end)
test('unsuitable spots simply give no marker and never fail composition', function()
    local function none(mutate)
        local t=world(); mutate(t)
        local p=marker_plan(t); assert(p.marker==nil); return p
    end
    local base=assert(marker_plan(world()).marker)
    local function at(t) return t.get_column(base.x,base.z) end
    none(function(t) at(t).status='water' end)
    none(function(t) at(t).status='unknown' end)
    none(function(t) at(t).status='structure' end)
    none(function(t) t:set_column(base.x,base.z,3) end)           -- steep
    none(function(t) at(t).band[0].kind='water' end)
    none(function(t) at(t).band[0].protected=true end)
    none(function(t) at(t).band[1]={kind='obstacle',material='mcl_core:stone',protected=false} end)
    none(function(t) at(t).band[1]={kind='replaceable',material='mcl_flowers:double_fern',protected=false} end)
    none(function(t) at(t).band[0].material='mcl_core:cobble' end) -- another road
    -- unsurveyed beyond the road: every candidate column is outside
    local t=world(); t.bounds.min_z=-2
    local p=compose(t,{x=40,y=0,z=0},NODE); assert(p and p.marker==nil)
    -- a plain plant is simply replaced
    local t2=world(); at(t2).band[1]={kind='replaceable',material='mcl_flowers:tallgrass',protected=false}
    assert(marker_plan(t2).marker.here.material=='mcl_flowers:tallgrass')
end)
test('marker is not added to writes or expectations, so the next seam is unaffected', function()
    local with=marker_plan(world()); local without=marker_plan(world(),false)
    assert(#with.writes==#without.writes and #with.expectations==#without.expectations)
    for i,w in ipairs(with.writes) do assert(key(w)==key(without.writes[i])) end
    local m=with.marker
    for _,e in ipairs(with.expectations) do assert(e.x~=m.x or e.z~=m.z) end
end)
test('the built marker is a wall post that later surveys treat as an obstacle', function()
    assert(classify({name=NODE,param2=0},false).kind=='obstacle')
end)
test('builder places the marker, and drops it silently if stale', function()
    local p=marker_plan(world()); local m=p.marker
    local function run(change)
        local queue,writes,outcome={},{},nil
        local ops={after=function(_,f) queue[#queue+1]=f end,load=function() end,now=function() return 0 end,
            access={get_node=function(q)
                if q.x==m.x and q.z==m.z then return {name=q.y<=0 and 'mcl_core:stone' or 'air',param2=0} end
                return access.get_node(q)
            end,has_metadata=access.has_metadata,is_protected=access.is_protected},
            has_timer=timer,classify=classify,write=function(q,n) writes[#writes+1]={pos=q,node=n} end}
        change(ops)
        assert(build.new(p,ops,function(e) outcome=e or 'ok' end))
        while #queue>0 do table.remove(queue,1)() end
        return outcome,writes
    end
    local outcome,writes=run(function() end)
    assert(outcome=='ok'); assert(#writes>0)
    local last=writes[#writes]
    assert(last.pos.x==m.x and last.pos.y==m.y and last.pos.z==m.z and last.node.name==NODE)
    local base=#writes
    for name,change in pairs({
        occupied=function(o) local g=o.access.get_node; o.access.get_node=function(q) if q.x==m.x and q.y==m.y and q.z==m.z then return {name='mcl_core:stone',param2=0} end return g(q) end end,
        protected=function(o) o.access.is_protected=function(q) return q.x==m.x and q.z==m.z end end,
        timer=function(o) o.has_timer=function(q) return q.x==m.x and q.z==m.z end end,
        unloaded=function(o) local g=o.access.get_node; o.access.get_node=function(q) if q.x==m.x and q.z==m.z then return nil end return g(q) end end,
        write_error=function(o) local w=o.write; o.write=function(q,n) if n.name==NODE then error('boom') end return w(q,n) end end,
    }) do
        local out,w=run(change)
        assert(out=='ok',name); assert(#w==base-1,name..' must drop only the marker')
    end
end)
print('ok - mile markers ('..count..' tests)')
