-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure, bounded candidate layout for rasterized road surfaces. This module is
-- not wired into construction: callers must also handle survey, seam and plan
-- persistence before using its output in the world. Names are the cobble family;
-- road_materials.skin maps the layout to the family actually built.
local shapes = {}
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')

local directions = {{1,0}, {0,1}, {-1,0}, {0,-1}}
-- VoxeLibre stair facedir points toward its high half.
local cobble = materials.default
local candidates = {
    {name=cobble.full, param2=0, kind='full'},
    {name=cobble.slab, param2=0, kind='slab'},
    {name=cobble.stair, param2=1, kind='stair', x=1, z=0},
    {name=cobble.stair, param2=0, kind='stair', x=0, z=1},
    {name=cobble.stair, param2=3, kind='stair', x=-1, z=0},
    {name=cobble.stair, param2=2, kind='stair', x=0, z=-1},
}
local function integer(n)
    return type(n)=='number' and n==n and n~=math.huge and n~=-math.huge
        and n==math.floor(n) and math.abs(n)<=31000
end
local function key(x,z)
    -- Lua 5.1 can stringify negative zero differently from positive zero.
    if x==0 then x=0 end
    if z==0 then z=0 end
    return x..':'..z
end
local function height(p,c,x,z)
    if c.kind=='full' then return 2*p.y+1 end
    if c.kind=='slab' then return 2*p.y end
    return 2*p.y+((x*c.x+z*c.z)>0 and 1 or 0)
end
local function compatible(a,ca,b,cb,dx,dz,limit)
    -- Compare both ends of the shared edge; a stair's side edge has two
    -- different elevations, unlike the ends facing up and down the stair.
    for _,s in ipairs({-1,1}) do
        local ax,az,bx,bz
        if dx~=0 then ax,az,bx,bz=dx,s,-dx,s
        else ax,az,bx,bz=s,dz,s,-dz end
        if math.abs(height(a,ca,ax,az)-height(b,cb,bx,bz))>(limit or 1) then return false end
    end
    return true
end

-- Relaxed pairs: an ordinary locked full block may meet one unlocked column
-- in either direction when the shared edge differs by at most two half-nodes
-- (one full block) at both ends. The unlocked column's own candidate is still
-- checked against its other neighbours. The locked side must be a full
-- candidate, so fixed slabs and stairs never take this exception.
local function relaxed_pair(a,ca,b,cb,dx,dz)
    local la,lb=a.locked==true,b.locked==true
    if la==lb then return false end
    local locked_candidate=la and ca or cb
    return locked_candidate.kind=='full' and compatible(a,ca,b,cb,dx,dz,2)
end

-- Input: dense array of unique integer {x,y,z,locked?} columns. Locked
-- columns remain full blocks. A locked column with name and param2 is instead
-- fixed to that single candidate shape (slab or stair). Returns a deterministic
-- array of node layouts, or nil and a reason. A bounded greedy choice can fail
-- even if a solution exists, so failure must never be interpreted as proof of
-- impossibility. Options: relaxed=true also accepts relaxed_pair steps; the
-- default strict layout is unchanged.
function shapes.layout(columns,options)
    local relaxed=type(options)=='table' and options.relaxed==true
    if type(columns)~='table' or #columns>50000 then return nil,'invalid or oversized surface' end
    local count=0
    for k in pairs(columns) do
        if type(k)~='number' or k~=math.floor(k) or k<1 or k>#columns then return nil,'surface must be a dense array' end
        count=count+1
    end
    if count~=#columns then return nil,'surface must be a dense array' end
    local list,map={},{}
    for _,p in ipairs(columns) do
        if type(p)~='table' or not integer(p.x) or not integer(p.y) or not integer(p.z)
            or (p.locked~=nil and type(p.locked)~='boolean')
            or (p.name~=nil and (p.locked~=true or type(p.name)~='string' or not integer(p.param2))) then return nil,'invalid surface column' end
        local id=key(p.x,p.z)
        if map[id] then return nil,'duplicate surface column' end
        local q={x=p.x,y=p.y,z=p.z,locked=p.locked,domain={}}
        if p.name~=nil then
            -- Any road family's node maps to the cobble candidate of the same shape;
            -- heights are family-agnostic and the fixed node name is kept below.
            local kind=materials.kind_of(p.name)
            if kind and materials.shape_ok(p.name,p.param2) then
                for i,c in ipairs(candidates) do
                    if c.kind==kind and c.param2==p.param2 then q.domain[i]=true end
                end
                q.fixed_name=p.name
            end
            if not next(q.domain) then return nil,'no candidate for fixed shape' end
        else
            for i=1,p.locked and 1 or #candidates do q.domain[i]=true end
        end
        list[#list+1]=q; map[id]=q
    end
    table.sort(list,function(a,b) return a.x<b.x or (a.x==b.x and a.z<b.z) end)
    local queue,queued,head={}, {},1
    local function enqueue(p)
        local id=key(p.x,p.z)
        if not queued[id] then queued[id]=true; queue[#queue+1]=p end
    end
    for _,p in ipairs(list) do enqueue(p) end
    local work=0
    local function propagate()
        while head<=#queue do
            local p=queue[head]; queue[head]=false; head=head+1; queued[key(p.x,p.z)]=nil
            for _,d in ipairs(directions) do
                local n=map[key(p.x+d[1],p.z+d[2])]
                if n then
                    local changed=false
                    for i,c in ipairs(candidates) do
                        if p.domain[i] then
                            local supported=false
                            for j,nc in ipairs(candidates) do
                                if n.domain[j] then
                                    work=work+1
                                    if work>4000000 then return nil,'layout work limit exceeded' end
                                    -- Two locked columns cannot change, so their step is accepted as
                                    -- ordinary full-block road (today's behavior).
                                    if (p.locked and n.locked) or compatible(p,c,n,nc,d[1],d[2])
                                        or (relaxed and relaxed_pair(p,c,n,nc,d[1],d[2])) then supported=true; break end
                                end
                            end
                            if not supported then p.domain[i]=nil; changed=true end
                        end
                    end
                    if changed then
                        if not next(p.domain) then return nil,'no compatible layout found' end
                        for _,e in ipairs(directions) do
                            local neighbor=map[key(p.x+e[1],p.z+e[2])]
                            if neighbor then enqueue(neighbor) end
                        end
                    end
                end
            end
        end
        queue={}; head=1
        return true
    end
    local ok,err=propagate(); if not ok then return nil,err end
    for _,p in ipairs(list) do
        local lower=false
        for _,d in ipairs(directions) do
            local n=map[key(p.x+d[1],p.z+d[2])]
            if n and n.y<p.y then lower=true end
        end
        local order=lower and {2,1,3,4,5,6} or {1,2,3,4,5,6}
        local chosen
        for _,i in ipairs(order) do if p.domain[i] then chosen=i; break end end
        p.domain={[chosen]=true}
        for _,d in ipairs(directions) do
            local n=map[key(p.x+d[1],p.z+d[2])]; if n then enqueue(n) end
        end
        ok,err=propagate(); if not ok then return nil,err end
    end
    local result={}
    for _,p in ipairs(list) do
        local i=next(p.domain); local c=candidates[i]
        result[#result+1]={x=p.x,y=p.y,z=p.z,name=p.fixed_name or c.name,param2=c.param2,fixed=p.fixed_name and true or nil}
    end
    return result
end
return shapes
