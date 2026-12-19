-- SPDX-License-Identifier: GPL-3.0-or-later
local dock=dofile('src/dock_candidates.lua')
local surface=dofile('src/surface.lua')
local function run(dx,dz,mode)
    local reads=0
    local ax,az=mode=='anchor' and 3 or 0,mode=='anchor' and 5 or 0
    local lx,lz=-dz,dx
    local function node(p)
        reads=reads+1
        local row=(p.x-ax)*dx+(p.z-az)*dz
        local side=(p.x-ax)*lx+(p.z-az)*lz
        local shore=mode=='mixed' and side==1 and 10 or 9
        if mode=='unknown' and row==9 then return nil end
        if mode=='river' and math.abs(side)>2 and row>=9 then return {name=p.y<=0 and 'mcl_core:sand' or 'air'} end
        if mode=='levels' and side%2==0 and row>=9 then return {name=p.y==1 and 'mcl_core:water_source' or 'air'} end
        if mode=='cliff' and row<9 then return {name=p.y<=2 and 'mcl_core:stone' or 'air'} end
        if row>=shore then
            if p.y==0 then return {name=mode=='flow' and 'mcl_core:water_flowing' or 'mcl_core:water_source'} end
            if p.y<0 then return {name='air'} end -- deep water, no seabed in window
        else
            if p.y<=0 then return {name='mcl_core:sand'} end
        end
        if mode=='blocked' and row==9 and side==0 and p.y==1 then return {name='mcl_core:stone'} end
        return {name='air'}
    end
    local access={get_node=node,has_metadata=function() return false end,is_protected=function(p)
        return mode=='protected' and p.x*dx+p.z*dz==9 and p.x*lx+p.z*lz==0 and p.y==1
    end,get_natural_light=function() return 15 end}
    local terrain={owner='roads',bounds={min_x=-100,max_x=100,min_z=-100,max_z=100,min_y=-2,max_y=5}}
    if mode=='clipped' then terrain.bounds.max_x=0; terrain.bounds.min_x=0 end
    if mode=='budget' then terrain.bounds.min_y=-2000 end
    local job=assert(dock.new(terrain,{x=ax,y=0,z=az},{x=dx,z=dz},access,surface.classify,function() return false end,dock.new_cycle()))
    local idle, first_candidate_idle = 0, nil
    while job.status=='running' do
        local before=reads
        job:step(mode=='assembly' and 1 or 100)
        assert(reads-before<=(mode=='assembly' and 1 or 100))
        if reads==before then idle=idle+1 else idle=0 end
        if #job.candidates>0 and not first_candidate_idle then first_candidate_idle=idle end
    end
    if mode=='assembly' then assert(first_candidate_idle and first_candidate_idle>100, 'observation assembly must yield repeatedly') end
    assert(job.metrics.observations<=200000 and job.metrics.sites<=256)
    return job
end
for _,d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
    local j=run(d[1],d[2]); assert(j.status=='succeeded' and #j.candidates>0)
    local c=j.candidates[1]; assert(c.landing.x==8*d[1] and c.landing.z==8*d[2]); assert(c.first_water_row==1 and c.length==11 and c.water_y==0)
    assert(c.arrival_heading==({['1:0']=0,['-1:0']=4,['0:1']=2,['0:-1']=6})[d[1]..':'..d[2]])
end
local anchored=run(1,0,'anchor'); assert(anchored.candidates[1].landing.x==11 and anchored.candidates[1].landing.z==5)
local ordered=run(1,0); assert(#ordered.candidates==3)
assert(ordered.candidates[1].lateral==0 and ordered.candidates[2].lateral==-4 and ordered.candidates[3].lateral==4)
local c=ordered.candidates[1]; local seen={}
for _,n in ipairs(c.observations) do seen[n.x..':'..n.y..':'..n.z]=n.name end
for side=-1,1 do assert(seen[(c.landing.x)..':0:'..(c.landing.z+side)]=='mcl_core:sand') end
for row=c.first_water_row,c.first_water_row+13 do for side=-4,4 do
    assert(seen[(c.landing.x+row)..':0:'..(c.landing.z+side)]=='mcl_core:water_source')
end end
local budget=run(1,0,'budget'); assert(budget.status=='failed' and budget.error.code=='observation_budget' and budget.metrics.observations==200000)
assert(not budget.error.reason:find('%.lua'), budget.error.reason)
local assembly=run(1,0,'assembly'); assert(#assembly.candidates>0)
local mixed=run(1,0,'mixed'); assert(mixed.candidates[1].first_water_row==2)
for _,mode in ipairs({'flow','clipped','unknown','river','levels','cliff'}) do local j=run(1,0,mode); assert(#j.candidates==0,mode) end
local protected=run(1,0,'protected'); for _,c in ipairs(protected.candidates) do assert(c.landing.z~=0 or c.landing.x~=8) end
local blocked=run(1,0,'blocked'); for _,c in ipairs(blocked.candidates) do assert(c.landing.z~=0 or c.landing.x~=8) end
-- Jobs within one cycle reuse observations and share one hard read budget.
local reads=0
local access={get_node=function(p) reads=reads+1; return {name='air'} end,
    has_metadata=function() return false end,is_protected=function() return false end,
    get_natural_light=function() return 15 end}
local timer=function() return false end
local terrain={owner='roads',bounds={min_x=-100,max_x=100,min_z=-100,max_z=100,min_y=-2,max_y=5}}
local cycle=dock.new_cycle()
local function start(endpoint)
    return assert(dock.new(terrain,endpoint,{x=1,z=0},access,surface.classify,timer,cycle))
end
local function finish(job) while job.status=='running' do job:step(1000) end end
local first=start({x=0,y=0,z=0})
local concurrent,err=dock.new(terrain,{x=0,y=0,z=0},{x=1,z=0},access,surface.classify,timer,cycle)
assert(not concurrent and err.code=='invalid_config')
finish(first); assert(first.status=='succeeded' and reads>0)
local prior=reads
local second=start({x=0,y=0,z=0}); finish(second)
assert(second.status=='succeeded' and reads==prior and second.metrics.observations==0)
terrain.bounds.min_y=-2000
local changed=start({x=0,y=0,z=0}); finish(changed)
assert(changed.status=='failed' and changed.error.code=='observation_budget')
assert(reads==200000 and changed.metrics.observations==200000-prior,
    'changed coverage must invalidate cached columns while retaining the cycle budget')
cycle=dock.new_cycle(); reads=0
local partial=start({x=0,y=0,z=0}); partial:step(10000); assert(reads>0 and partial.status=='running')
partial:cancel(); local spent=reads
local remaining=start({x=0,y=0,z=0}); finish(remaining)
assert(remaining.status=='failed' and remaining.error.code=='observation_budget')
assert(reads==200000 and remaining.metrics.observations==200000-spent)
local after=start({x=4,y=0,z=0}); finish(after)
assert(after.status=='failed' and after.error.code=='observation_budget' and reads==200000)
-- Direct candidates preserve all three cap nodes and start at the first
-- untouched row, for every cardinal orientation and both permitted heights.
for _,d in ipairs({{1,0,0},{0,1,2},{-1,0,4},{0,-1,6}}) do
    for rise=0,1 do
        local dx,dz,h=d[1],d[2],d[3]
        local patch={endpoint={x=0,y=1,z=0},heading=h,surfaces={},preserved={}}
        for side=-1,1 do
            local p={x=dx-dz*side,y=1,z=dz+dx*side}
            patch.surfaces[#patch.surfaces+1]=p
            patch.preserved[#patch.preserved+1]={x=p.x,y=1,z=p.z,name='mcl_core:cobble',param2=0}
        end
        local terrain={owner='roads',bounds={min_x=-100,max_x=100,min_z=-100,max_z=100,min_y=-2,max_y=5}}
        local w=rise
        local reads=0
        local angled=false
        local access={get_node=function(p)
            reads=reads+1
            local row=p.x*dx+p.z*dz
            if row<=1 then return {name=p.y<=1 and 'mcl_core:cobble' or 'air'} end
            local side=-p.x*dz+p.z*dx
            if angled and ((row==2 and side>=0) or (row>=3 and row<=4 and side>=2)) then
                return {name=p.y<=w and 'mcl_core:stone' or 'air'}
            end
            return {name=p.y==w and 'mcl_core:water_source' or 'air'}
        end,has_metadata=function() return false end,is_protected=function() return false end,
            get_natural_light=function() return 15 end}
        local function discover(preferred)
            local j=assert(dock.new(terrain,patch.endpoint,preferred or {x=dx,z=dz},access,surface.classify,timer,dock.new_cycle(),patch))
            while j.status=='running' do local before=reads; j:step(20); assert(reads-before<=20) end
            assert(j.status=='succeeded')
            return j
        end
        local j=discover()
        local c=assert(j.candidates[1]); assert(c.version==2 and c.landing.y==1 and c.deck_y==1+rise)
        assert(c.deck_start_row==2 and c.first_water_row==2 and c.forward==0 and c.lateral==0)
        assert(dofile('src/dock_geometry.lua').direct_join(c,patch))
        assert(dofile('src/dock_geometry.lua').evidence(c,terrain.bounds,surface.classify))
        local turned=discover({x=-dz,z=dx}).candidates[1]
        assert(turned and turned.version==2 and turned.direction.x==dx and turned.direction.z==dz)
        angled=true
        local coast=assert(discover().candidates[1])
        assert(coast.version==2 and coast.first_water_row==3 and coast.broad_water_row==5)
        assert(dofile('src/dock_geometry.lua').evidence(coast,terrain.bounds,surface.classify))
        for _,p in ipairs(coast.observations) do
            if p.x==3*dx and p.z==3*dz and p.y==w then
                p.name='mcl_core:water_flowing'; p.material=p.name; break
            end
        end
        assert(not dofile('src/dock_geometry.lua').evidence(coast,terrain.bounds,surface.classify))
        patch.preserved[1].name='mcl_stairs:slab_cobble'
        for _,candidate in ipairs(discover().candidates) do assert(candidate.version~=2) end
    end
end
print('dock candidate tests passed')
