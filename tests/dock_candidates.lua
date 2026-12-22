-- SPDX-License-Identifier: GPL-3.0-or-later
local dock=dofile('src/dock_candidates.lua')
local surface=dofile('src/surface.lua')
local geometry=dofile('src/dock_geometry.lua')
local timer=function() return false end
local SAND,WATER,AIR='mcl_core:sand','mcl_core:water_source','air'

-- A lazily computed, realistic survey: the real surface.inspect run over one
-- column at a time on the same world the live reads see (unless a separate
-- survey world is given). Survey reads are not live observations.
local function survey(bounds,node)
    local b={} for k,v in pairs(bounds) do b[k]=v end
    local raw={get_node=node,has_metadata=function() return false end,is_protected=function() return false end,
        get_natural_light=function() return 15 end}
    local columns,lookups={},0
    return function(x,z)
        lookups=lookups+1
        if x<b.min_x or x>b.max_x or z<b.min_z or z>b.max_z then return {status='outside'} end
        local key=x..':'..z
        if not columns[key] then
            local t=assert(surface.inspect({min_x=x,max_x=x,min_z=z,max_z=z,min_y=b.min_y,max_y=b.max_y},'roads',raw,surface.classify))
            columns[key]=t.get_column(x,z)
        end
        return columns[key]
    end,function() return lookups end
end

-- World along a row axis (rows from the anchor, sides to its left). Land is
-- sand up to y=0; water is a source at y=0 over a sand seabed.
local function world(dx,dz,mode,anchor)
    local ax,az=anchor and 3 or 0,anchor and 5 or 0
    local lx,lz=-dz,dx
    return function(p)
        local row=(p.x-ax)*dx+(p.z-az)*dz
        local side=(p.x-ax)*lx+(p.z-az)*lz
        local shore=mode=='mixed' and side==1 and 10 or 9
        if mode=='unknown' and row==9 then return nil end
        if mode=='river' and math.abs(side)>2 and row>=9 then return {name=p.y<=0 and SAND or AIR} end
        if mode=='levels' and side%2==0 and row>=9 then return {name=p.y<1 and SAND or p.y==1 and WATER or AIR} end
        if mode=='cliff' and row<9 then return {name=p.y<=2 and 'mcl_core:stone' or AIR} end
        local wet=row>=shore
        if mode=='pond' then wet=wet and row<=24 and math.abs(side)<=5 end
        -- A basin wide enough for the dock, then a channel one node wide.
        if mode=='channel' then wet=wet and (row<=22 and math.abs(side)<=4 or side==0) end
        if type(mode)=='table' and mode.sea_to then wet=wet and row<=mode.sea_to and math.abs(side)<=4 end
        if wet then
            if p.y==0 then return {name=mode=='flow' and 'mcl_core:water_flowing' or mode=='frozen' and 'mcl_core:ice' or WATER} end
            if p.y<0 then return {name=SAND} end
        else
            if p.y<=0 then return {name=SAND} end
        end
        if mode=='blocked' and row==9 and side==0 and p.y==1 then return {name='mcl_core:stone'} end
        return {name=AIR}
    end
end

local BOUNDS={min_x=-100,max_x=100,min_z=-100,max_z=100,min_y=-6,max_y=8}
local function bounds(extra) local b={} for k,v in pairs(BOUNDS) do b[k]=v end for k,v in pairs(extra or {}) do b[k]=v end return b end

-- opts: live (replaces live nodes only), meta/timer/protected(p) -> boolean, light(p) -> number,
-- get_column (replaces the survey), bounds, cycle, mode of stepping.
local function setup(dx,dz,mode,opts)
    opts=opts or {}
    local node=world(dx,dz,mode,opts.anchor)
    local reads,column_reads,live_calls=0,{},0
    local access={get_node=function(p)
        reads=reads+1
        local k=p.x..':'..p.z; column_reads[k]=(column_reads[k] or 0)+1
        if opts.live then local n=opts.live(p,node); if n~=nil then return n or nil end end
        return node(p)
    end,has_metadata=function(p) return opts.meta and opts.meta(p) or false end,
        is_protected=function(p) return opts.protected and opts.protected(p) or false end,
        get_natural_light=function(p) return opts.light and opts.light(p) or 15 end}
    local b=bounds(opts.bounds)
    local get_column,lookups=survey(b,opts.survey_node or node)
    local terrain={owner='roads',bounds=b,get_column=opts.get_column or get_column}
    return {terrain=terrain,access=access,reads=function() return reads end,lookups=lookups,column_reads=column_reads,
        endpoint={x=opts.anchor and 3 or 0,y=0,z=opts.anchor and 5 or 0},outward={x=dx,z=dz}}
end
local function drive(s,job,per)
    local idle=0
    while job.status=='running' do
        local before,lbefore=s.reads(),s.lookups()
        job:step(per or 100)
        assert((s.reads()-before)+(s.lookups()-lbefore)<=(per or 100),'a step exceeded its work allowance')
    end
    return job
end
local function start(s,cycle,patch)
    return assert(dock.new(s.terrain,s.endpoint,s.outward,s.access,surface.classify,timer,cycle or dock.new_cycle(),patch))
end
local function run(dx,dz,mode,opts)
    local s=setup(dx,dz,mode,opts)
    local job=drive(s,start(s,opts and opts.cycle),opts and opts.per)
    assert(job.metrics.observations<=200000 and job.metrics.sites<=256)
    return job,s
end
local function has_landing(job,x,z) for _,c in ipairs(job.candidates) do if c.landing.x==x and c.landing.z==z then return true end end return false end
local function evidence(c,terrain) return geometry.evidence(c,terrain.bounds,surface.classify) end

for _,d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
    local j,s=run(d[1],d[2]); assert(j.status=='succeeded' and #j.candidates>0)
    local c=j.candidates[1]; assert(c.landing.x==8*d[1] and c.landing.z==8*d[2]); assert(c.first_water_row==1 and c.length==11 and c.water_y==0)
    assert(c.arrival_heading==({['1:0']=0,['-1:0']=4,['0:1']=2,['0:-1']=6})[d[1]..':'..d[2]])
    assert(evidence(c,s.terrain))
end
local anchored=run(1,0,'anchor',{anchor=true}); assert(anchored.candidates[1].landing.x==11 and anchored.candidates[1].landing.z==5)
local ordered,os_=run(1,0); assert(#ordered.candidates==3)
assert(ordered.candidates[1].lateral==0 and ordered.candidates[2].lateral==-4 and ordered.candidates[3].lateral==4)
local c=ordered.candidates[1]; local seen={}
for _,n in ipairs(c.observations) do seen[n.x..':'..n.y..':'..n.z]=n.name end
for side=-1,1 do assert(seen[(c.landing.x)..':0:'..(c.landing.z+side)]=='mcl_core:sand') end
for row=c.first_water_row,c.first_water_row+13 do for side=-4,4 do
    assert(seen[(c.landing.x+row)..':0:'..(c.landing.z+side)]=='mcl_core:water_source')
end end
for _,cand in ipairs(ordered.candidates) do assert(evidence(cand,os_.terrain)) end
-- Live columns run from the top of the bounds down to one node below the water.
for _,n in ipairs(c.observations) do assert(n.y>=-1 and n.y<=8) end
assert(ordered.metrics.sites==3 and ordered.metrics.considered==3 and ordered.metrics.boat_rejected==0)
local mixed=run(1,0,'mixed'); assert(mixed.candidates[1].first_water_row==2)
for _,mode in ipairs({'flow','clipped','unknown','river','levels','cliff'}) do
    local opts=mode=='clipped' and {bounds={min_x=0,max_x=0}} or nil
    local j=run(1,0,mode,opts); assert(#j.candidates==0,mode)
end
-- Rejections are counted by reason (#181): ice is its own reason, not an unexplained lack of water.
do
    local ice=run(1,0,'frozen')
    assert(#ice.candidates==0 and (ice.metrics.reasons.frozen or 0)>0 and not ice.metrics.reasons.no_water, 'frozen')
    local dry=run(1,0)
    assert(not dry.metrics.reasons.frozen)
end
local protected=run(1,0,'protected',{protected=function(p) return p.x==9 and p.z==0 and p.y==1 end})
assert(#protected.candidates>0 and not has_landing(protected,8,0))
local blocked=run(1,0,'blocked'); assert(#blocked.candidates>0 and not has_landing(blocked,8,0))
local assembly=run(1,0,'assembly',{per=1}); assert(#assembly.candidates>0)

-- The survey only prefilters. Live nodes that disagree with it still fail
-- closed, each for its own reason; the other sites are unaffected.
local function stale(name,opts)
    local j=run(1,0,nil,opts)
    assert(j.status=='succeeded' and #j.candidates>0 and not has_landing(j,8,0),name)
end
stale('metadata',{meta=function(p) return p.x==9 and p.z==0 and p.y==2 end})
do
    local timers=function(p) return p.x==9 and p.z==0 and p.y==1 end
    local s=setup(1,0,nil)
    local job=assert(dock.new(s.terrain,s.endpoint,s.outward,s.access,surface.classify,timers,dock.new_cycle()))
    drive(s,job); assert(#job.candidates>0 and not has_landing(job,8,0),'timer')
end
stale('daylight',{light=function(p) return (p.x==9 and p.z==0) and 14 or 15 end})
stale('protection',{protected=function(p) return p.x==8 and p.z==0 and p.y==-1 end})
stale('support',{live=function(p) if p.x==8 and p.z==0 and p.y==-1 then return {name=AIR} end end})
stale('wrong node',{live=function(p) if p.x==9 and p.z==0 and p.y==0 then return {name='mcl_core:water_flowing'} end end})
stale('unknown live',{live=function(p) if p.x==9 and p.z==0 and p.y==3 then return false end end})
do -- a bad node stops the column read at once
    local j,s=run(1,0,nil,{live=function(p) if p.x==9 and p.z==0 and p.y==8 then return {name='mcl_core:stone'} end end})
    assert(not has_landing(j,8,0) and s.column_reads['9:0']==1, tostring(s.column_reads['9:0']))
end
do -- the survey never approves a site by itself
    local j=run(1,0,nil,{live=function(p) if p.x>=9 and p.y==0 then return {name=AIR} end end})
    assert(#j.candidates==0)
end

-- Survey prefilter: masked, unknown, outside or unexpected columns reject
-- every site before any live read.
local function nolive(name,column)
    local s=setup(1,0,nil,{get_column=column})
    local job=drive(s,start(s))
    assert(job.status=='succeeded' and #job.candidates==0 and s.reads()==0 and job.metrics.sites==0,name)
    assert(job.metrics.considered>0)
end
nolive('masked',function() return {status='structure',reason='Towns exclusion'} end)
nolive('unknown',function() return {status='unknown',reason='missing column'} end)
nolive('outside',function() return {status='outside'} end)
nolive('water without blockers',function() return {status='water',reason='water'} end)
nolive('flowing water',function() return {status='water',blockers={{y=0,kind='water',material='mcl_core:water_flowing'}}} end)
do
    local s=setup(1,0,nil); local real=s.terrain.get_column
    -- masking only the water columns of the first site still lets the others through
    s.terrain.get_column=function(x,z) if x>=9 and x<=22 and z>=-1 and z<=1 then return {status='structure'} end return real(x,z) end
    local job=drive(s,start(s)); assert(#job.candidates>0 and not has_landing(job,8,0))
    local lookups=s.lookups()
    assert(lookups>0)
end

-- Budget. A tall world makes every live column expensive.
do
    local j,s=run(1,0,nil,{bounds={max_y=1000}})
    assert(j.status=='succeeded' and #j.candidates>=1 and j.truncated and j.metrics.truncated and j.metrics.observations==200000)
    local f,fs=run(1,0,nil,{bounds={max_y=2000}})
    assert(f.status=='failed' and f.error.code=='observation_budget' and f.metrics.observations==200000 and not f.truncated)
    assert(not f.error.reason:find('%.lua'),f.error.reason)
    -- a tall survey fits when the dock window is short: cost does not depend on the survey depth
    local shallow=run(1,0,nil,{bounds={max_y=60}})
    local deep=run(1,0,nil,{bounds={max_y=60,min_y=-1500}})
    assert(#shallow.candidates==3 and not shallow.truncated and shallow.metrics.observations==deep.metrics.observations)
    assert(shallow.metrics.observations<200000)
end

-- Jobs within one cycle reuse observations and share one hard read budget.
do
    local s=setup(1,0,nil)
    local cycle=dock.new_cycle()
    local first=start(s,cycle)
    local concurrent,err=dock.new(s.terrain,s.endpoint,s.outward,s.access,surface.classify,timer,cycle)
    assert(not concurrent and err.code=='invalid_config')
    drive(s,first); assert(first.status=='succeeded' and s.reads()>0)
    local prior=s.reads()
    local second=drive(s,start(s,cycle))
    assert(second.status=='succeeded' and s.reads()==prior and second.metrics.observations==0)
    -- changed coverage invalidates the cached columns but keeps the spent budget
    local cyc=dock.new_cycle()
    local a=assert(dock.new(s.terrain,s.endpoint,s.outward,s.access,surface.classify,timer,cyc)); drive(s,a)
    local spent=a.metrics.observations
    local grown=setup(1,0,nil,{bounds={max_y=2000}})
    local changed=assert(dock.new(grown.terrain,s.endpoint,s.outward,s.access,surface.classify,timer,cyc))
    while changed.status=='running' do changed:step(1000) end
    assert(changed.status=='failed' and changed.error.code=='observation_budget')
    assert(changed.metrics.observations==200000-spent,'changed coverage must invalidate cached columns while retaining the cycle budget')
    -- a cancelled job spends its reads
    local cyc2=dock.new_cycle()
    local t=setup(1,0,nil,{bounds={max_y=2000}})
    local partial=assert(dock.new(t.terrain,t.endpoint,t.outward,t.access,surface.classify,timer,cyc2))
    partial:step(10000); assert(t.reads()>0 and partial.status=='running')
    partial:cancel(); local used=t.reads()
    local remaining=assert(dock.new(t.terrain,t.endpoint,t.outward,t.access,surface.classify,timer,cyc2))
    while remaining.status=='running' do remaining:step(10000) end
    assert(remaining.status=='failed' and remaining.error.code=='observation_budget')
    assert(t.reads()==200000 and remaining.metrics.observations==200000-used)
    local after=assert(dock.new(t.terrain,{x=-3,y=0,z=0},t.outward,t.access,surface.classify,timer,cyc2))
    while after.status=='running' do after:step(10000) end
    assert(after.status=='failed' and after.error.code=='observation_budget' and t.reads()==200000)
end

-- Boat water: the water beyond the tip must be open enough to sail away.
do
    local pond=run(1,0,'pond'); assert(#pond.candidates==0 and pond.metrics.boat_rejected>0 and pond.metrics.sites==0)
    local channel=run(1,0,'channel'); assert(#channel.candidates==0 and channel.metrics.boat_rejected>0 and channel.metrics.sites==0)
    local sea=run(1,0); assert(#sea.candidates==3 and sea.metrics.boat_rejected==0)
    -- exactly 32 nodes of straight-line room, measured from two rows past the tip
    local short=run(1,0,{sea_to=52}); assert(#short.candidates==0 and short.metrics.boat_rejected>0)
    local enough=run(1,0,{sea_to=53}); assert(#enough.candidates==1 and has_landing(enough,8,0))
    -- the rule uses no live reads before a site passes it
    local _,ps=run(1,0,'pond'); assert(ps.reads()==0)
end

-- Landings needing a long loop are tried last; they are never dropped.
do
    local s=setup(1,0,nil); local real=s.terrain.get_column
    -- the only lattice node from which the first landing can be entered is masked
    s.terrain.get_column=function(x,z) if x==4 and z==0 then return {status='structure'} end return real(x,z) end
    local job=drive(s,start(s))
    -- the loop-only landing is not dropped; it just ranks after the next ones
    assert(job.status=='succeeded' and #job.candidates==3 and job.metrics.deferred==1)
    assert(job.candidates[1].lateral==-4 and job.candidates[2].lateral==4 and job.candidates[3].lateral==-8)
    assert(not has_landing(job,8,0))
    -- with nothing else to find, the late landing is still tried and found
    local narrow=setup(1,0,{sea_to=70}); local nreal=narrow.terrain.get_column
    narrow.terrain.get_column=function(x,z) if x==4 and z==0 then return {status='structure'} end return nreal(x,z) end
    local late=drive(narrow,start(narrow))
    assert(#late.candidates==1 and late.candidates[1].landing.x==8 and late.candidates[1].landing.z==0 and late.metrics.deferred==1)
    assert(evidence(late.candidates[1],narrow.terrain))
    -- without a mask nothing is deferred and the nearest landing leads
    local plain=run(1,0); assert(plain.candidates[1].lateral==0 and plain.metrics.deferred==0)
end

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
        local w=rise
        local angled=false
        local node=function(p)
            local row=p.x*dx+p.z*dz
            if row<=1 then return {name=p.y<=1 and 'mcl_core:cobble' or AIR} end
            local side=-p.x*dz+p.z*dx
            if angled and ((row==2 and side>=0) or (row>=3 and row<=4 and side>=2)) then
                return {name=p.y<=w and 'mcl_core:stone' or AIR}
            end
            if p.y<w then return {name=SAND} end
            return {name=p.y==w and WATER or AIR}
        end
        local reads=0
        local access={get_node=function(p) reads=reads+1; return node(p) end,has_metadata=function() return false end,
            is_protected=function() return false end,get_natural_light=function() return 15 end}
        local terrain={owner='roads',bounds=bounds()}
        local lookups
        terrain.get_column,lookups=survey(terrain.bounds,function(p) return node(p) end)
        local function discover(preferred)
            local j=assert(dock.new(terrain,patch.endpoint,preferred or {x=dx,z=dz},access,surface.classify,timer,dock.new_cycle(),patch))
            while j.status=='running' do local before,lb=reads,lookups(); j:step(20); assert(reads-before+lookups()-lb<=20) end
            assert(j.status=='succeeded')
            return j
        end
        local j=discover()
        local c=assert(j.candidates[1]); assert(c.version==2 and c.landing.y==1 and c.deck_y==1+rise)
        assert(c.deck_start_row==2 and c.first_water_row==2 and c.forward==0 and c.lateral==0)
        assert(geometry.direct_join(c,patch))
        assert(evidence(c,terrain))
        local turned=discover({x=-dz,z=dx}).candidates[1]
        assert(turned and turned.version==2 and turned.direction.x==dx and turned.direction.z==dz)
        angled=true
        terrain.get_column,lookups=survey(terrain.bounds,function(p) return node(p) end)
        local coast=assert(discover().candidates[1])
        assert(coast.version==2 and coast.first_water_row==3 and coast.broad_water_row==5)
        assert(evidence(coast,terrain))
        for _,p in ipairs(coast.observations) do
            if p.x==3*dx and p.z==3*dz and p.y==w then
                p.name='mcl_core:water_flowing'; p.material=p.name; break
            end
        end
        assert(not evidence(coast,terrain))
        patch.preserved[1].name='mcl_stairs:slab_cobble'
        for _,candidate in ipairs(discover().candidates) do assert(candidate.version~=2) end
    end
end
print('dock candidate tests passed')
