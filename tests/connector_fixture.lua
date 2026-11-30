-- Deterministic Towns-compatible ramp fixture. Coordinates are relative to
-- the selection; a long cobble street behind it makes the outward suffix
-- the unique bounded continuation.
local fixture={}
function fixture.new(direction,descending,width)
    local overrides={}
    local function key(x,y,z)
        if x==0 then x=0 end; if y==0 then y=0 end; if z==0 then z=0 end
        return x..':'..y..':'..z
    end
    local d=direction or {x=1,z=0,p2=1}; width=width or 2
    local tx,tz=-d.z,d.x
    local function put(n,l,y,name,p2)
        overrides[key(n*d.x+l*tx,y,n*d.z+l*tz)]={name=name,param2=p2 or 0}
    end
    local base=descending and 2 or 0
    for l=0,width-1 do
        for n=-16,0 do put(n,l,descending and 2 or 1,'mcl_core:cobble') end
        if descending then
            put(1,l,2,'mcl_stairs:stair_cobble',(d.p2+2)%4)
            put(2,l,2,'mcl_stairs:slab_cobble')
            put(3,l,1,'mcl_core:cobble')
            put(3,l,2,'air')
        else
            put(1,l,1,'mcl_stairs:stair_cobble',d.p2)
            put(2,l,1,'mcl_core:cobble')
            put(2,l,2,'mcl_stairs:slab_cobble')
            put(3,l,1,'mcl_core:cobble')
            put(3,l,2,'mcl_core:cobble')
        end
    end
    local access={}
    function access.get_node(p)
        local n=p.x*d.x+p.z*d.z
        local y=n>=4 and (descending and 1 or 2) or base
        return overrides[key(p.x,p.y,p.z)] or {name=p.y<=y and 'mcl_core:stone' or 'air',param2=0}
    end
    function access.has_metadata() return false end
    function access.is_protected() return false end
    function access.get_natural_light() return 15 end
    return access,overrides,{x=d.x*0.75,y=descending and 2.5 or 1,z=d.z*0.75},d
end

-- Published-exit fixture: a Towns-style exit at the origin whose nodes follow
-- a profile (as published by towns_api) and whose seam meets natural terrain
-- at seam_y. kind is 'flat', 'down' (stair, slab, descends outward) or 'up'.
-- Returns access, overrides, descriptor, target, direction.
-- opts (optional) models graded terrain: opts.profile replaces the profile and
-- opts.ground(n,l) gives the natural ground y at seam row n>=#profile and
-- lateral offset l, instead of an infinite plane at seam_y.
local stair,slab,full='mcl_stairs:stair_cobble','mcl_stairs:slab_cobble','mcl_core:cobble'
function fixture.exit(direction,kind,width,opts)
    local d=direction or {x=1,z=0,p2=1}; width=width or 2; kind=kind or 'flat'
    opts=opts or {}
    local profile,seam_y
    if opts.profile then
        profile=opts.profile; seam_y=profile[#profile].y
    elseif kind=='flat' then
        profile={}; for n=1,6 do profile[n]={y=1,name=full,param2=0} end; seam_y=1
    elseif kind=='down' then
        profile={{y=2,name=full,param2=0},{y=2,name=stair,param2=(d.p2+2)%4},{y=2,name=slab,param2=0}}; seam_y=1
    else
        profile={{y=1,name=stair,param2=d.p2},{y=1,name=full,param2=0},{y=2,name=slab,param2=0}}; seam_y=2
    end
    local L=#profile
    local tx,tz=-d.z,d.x
    local overrides={}
    local function key(x,y,z)
        if x==0 then x=0 end; if y==0 then y=0 end; if z==0 then z=0 end
        return x..':'..y..':'..z
    end
    for n=0,L-1 do for l=0,width-1 do
        local e=profile[n+1]
        overrides[key(n*d.x+l*tx,e.y,n*d.z+l*tz)]={name=e.name,param2=e.param2}
    end end
    local access={}
    function access.get_node(p)
        local n=p.x*d.x+p.z*d.z
        local ground=n>=L and seam_y or profile[math.max(n,0)+1].y-1
        if n>=L and opts.ground then ground=opts.ground(n,p.x*tx+p.z*tz) end
        return overrides[key(p.x,p.y,p.z)] or {name=p.y<=ground and 'mcl_core:stone' or 'air',param2=0}
    end
    function access.has_metadata() return false end
    function access.is_protected() return false end
    function access.get_natural_light() return 15 end
    local columns={}
    for l=0,width-1 do columns[#columns+1]={x=l*tx,z=l*tz} end
    local descriptor={api_version=1,settlement_id='auto:0:0',exit_id='fixture',source='street',
        direction={x=d.x,z=d.z},anchor={x=0,y=profile[1].y,z=0},offsets={min=0,max=width-1},
        length=L,profile=profile}
    return access,overrides,descriptor,{x=d.x*(L+20),z=d.z*(L+20)},d
end

-- The two graded exits Towns published in the first engine playtest. Each is
-- {direction,width,opts}; pass to fixture.exit(direction,nil,width,opts).
local function falling(base,from,step)
    return function(n,l)
        return base[math.max(1,math.min(#base,l+1))]-math.floor((n-from)/step)
    end
end
-- Exit 1: the slope continues past the seam, 24 at the seam row then falling.
local down={24,23,23,23,23,22,22,21}
fixture.slope_continues={
    direction={x=1,z=0,p2=1},width=4,
    opts={profile={{y=26,name=slab,param2=0},{y=25,name=full,param2=0},{y=25,name=full,param2=0},
            {y=25,name=slab,param2=0},{y=24,name=full,param2=0}},
        ground=function(n,l)
            local i=n-5+1
            if i<=#down then return down[i] end
            return 21-math.floor((i-#down)/5)
        end}}
-- Exit 2: the seam row slopes across the strip (28 28 29 29), then falls.
fixture.slope_across={
    direction={x=0,z=-1,p2=2},width=4,
    opts={profile={{y=26,name=stair,param2=2},{y=27,name=stair,param2=2},{y=28,name=stair,param2=2},
            {y=29,name=slab,param2=0},{y=29,name=full,param2=0}},
        ground=falling({28,28,29,29},5,5)}}
return fixture
