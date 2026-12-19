-- SPDX-License-Identifier: GPL-3.0-or-later
-- Read-only terminal dock discovery. Call step from the caller's existing
-- scheduled work loop; no mapblocks are loaded or emerged here.
local dock = {}
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
local MAX_OBSERVATIONS, MAX_SITES, MAX_RESULTS = 200000, 256, 3
local function integer(n) return type(n)=='number' and n==math.floor(n) and math.abs(n)<=31000 end
local function copy(t) if type(t)~='table' then return t end local r={} for k,v in pairs(t) do r[k]=copy(v) end return r end
local cycles=setmetatable({}, {__mode='k'})

-- Create exactly one context for each growth cycle, shared by all its jobs.
function dock.new_cycle()
    local token={}
    cycles[token]={cache={}, observations=0}
    return token
end

local function fail(reason) return nil,{code='invalid_config',reason=reason} end

-- The full-height scan is independent of natural seabed discovery. Each node
-- is observed once per column, and yielded before the next read. Metadata,
-- timer and protection are captured alongside exact node identity for later
-- composition and stale-plan validation. Unknown values fail closed.
function dock.new(terrain, endpoint, outward, access, classify, has_timer, cycle, patch)
    if type(terrain)~='table' or type(terrain.bounds)~='table' or type(terrain.owner)~='string'
        or type(endpoint)~='table' or not integer(endpoint.x) or not integer(endpoint.y) or not integer(endpoint.z)
        or type(outward)~='table' or type(outward.x)~='number' or type(outward.z)~='number'
        or outward.x~=outward.x or outward.z~=outward.z or math.abs(outward.x)==math.huge or math.abs(outward.z)==math.huge
        or (outward.x==0 and outward.z==0) or type(access)~='table'
        or type(access.get_node)~='function' or type(access.has_metadata)~='function'
        or type(access.is_protected)~='function' or type(access.get_natural_light)~='function'
        or type(classify)~='function' or type(has_timer)~='function' then return fail('missing discovery dependencies') end
    local shared=cycles[cycle]
    if not shared then return fail('missing discovery cycle') end
    if shared.active then return fail('discovery cycle already has an active job') end
    local b=copy(terrain.bounds)
    for _,k in ipairs({'min_x','max_x','min_y','max_y','min_z','max_z'}) do if not integer(b[k]) then return fail('invalid coverage') end end
    if b.min_x>b.max_x or b.min_y>b.max_y or b.min_z>b.max_z then return fail('invalid coverage') end
    if shared.bounds then
        if shared.owner~=terrain.owner or shared.access~=access or shared.classify~=classify or shared.has_timer~=has_timer then
            return fail('discovery cycle dependencies changed')
        end
        for _,k in ipairs({'min_x','max_x','min_y','max_y','min_z','max_z'}) do
            if shared.bounds[k]~=b[k] then shared.cache={}; break end
        end
        shared.bounds=b
    else
        shared.bounds,shared.owner,shared.access,shared.classify,shared.has_timer=b,terrain.owner,access,classify,has_timer
    end
    -- Equal magnitudes choose the X axis; signs choose its positive/negative direction.
    local dx,dz,h
    if math.abs(outward.x)>=math.abs(outward.z) then dx=outward.x>0 and 1 or -1; dz=0; h=dx==1 and 0 or 4
    else dx=0; dz=outward.z>0 and 1 or -1; h=dz==1 and 2 or 6 end
    local lx,lz=-dz,dx
    local sites={}
    -- A direct terminal begins beyond the existing raster's one-node cap.
    -- A malformed or turning cap simply leaves the ordinary discovery intact.
    local direct_dirs={[0]={1,0},[2]={0,1},[4]={-1,0},[6]={0,-1}}
    local dd=type(patch)=='table' and direct_dirs[patch.heading]
    local direct = dd and type(patch)=='table' and type(patch.endpoint)=='table'
        and patch.endpoint.x==endpoint.x and patch.endpoint.y==endpoint.y and patch.endpoint.z==endpoint.z
        and type(patch.surfaces)=='table' and type(patch.preserved)=='table'
    if direct then
        local dx,dz=dd[1],dd[2]
        local lx,lz=-dz,dx
        local fronts, nodes = {}, {}
        for _,p in ipairs(patch.preserved) do
            if type(p)=='table' then nodes[tostring(p.x)..':'..tostring(p.y)..':'..tostring(p.z)]=p end
        end
        for _,p in ipairs(patch.surfaces) do
            if type(p)~='table' or not integer(p.x) or not integer(p.y) or not integer(p.z) then direct=false; break end
            local row=(p.x-endpoint.x)*dx+(p.z-endpoint.z)*dz
            local side=(p.x-endpoint.x)*lx+(p.z-endpoint.z)*lz
            if row>1 then direct=false; break end
            if row==1 and math.abs(side)<=1 then
                local n=nodes[p.x..':'..p.y..':'..p.z]
                if p.y~=endpoint.y or not n or not materials.is_road_full(n.name) or (n.param2 or 0)~=0 then direct=false; break end
                fronts[side]=true
            end
        end
        direct=direct and fronts[-1] and fronts[0] and fronts[1]
    end
    if direct then sites[1]={x=endpoint.x,z=endpoint.z,forward=0,lateral=0,distance2=0,direct=true,dx=dd[1],dz=dd[2],heading=patch.heading} end
    for forward=8,64,4 do for lateral=-24,24,4 do
        sites[#sites+1]={x=endpoint.x+dx*forward+lx*lateral,z=endpoint.z+dz*forward+lz*lateral,
            forward=forward,lateral=lateral,distance2=forward*forward+lateral*lateral}
    end end
    table.sort(sites,function(a,c)
        if a.distance2~=c.distance2 then return a.distance2<c.distance2 end
        if math.abs(a.lateral)~=math.abs(c.lateral) then return math.abs(a.lateral)<math.abs(c.lateral) end
        if a.lateral~=c.lateral then return a.lateral<c.lateral end
        if a.x~=c.x then return a.x<c.x end return a.z<c.z
    end)
    local state={status='running',metrics={sites=0,observations=0,columns=0},candidates={}}
    local cache=shared.cache
    shared.active=true
    local function column(x,z)
        -- Cached lookups also consume a work unit; otherwise a large run of
        -- already inspected columns could monopolize one scheduler callback.
        coroutine.yield('work')
        local key=x..':'..z
        if cache[key] then return cache[key] end
        local col={nodes={}}; cache[key]=col; state.metrics.columns=state.metrics.columns+1
        for y=b.max_y,b.min_y,-1 do
            if shared.observations>=MAX_OBSERVATIONS then error('observation_budget: dock observation budget exhausted',0) end
            coroutine.yield('read')
            state.metrics.observations=state.metrics.observations+1
            shared.observations=shared.observations+1
            local p={x=x,y=y,z=z}
            local ok,n=pcall(access.get_node,p)
            if not ok or type(n)~='table' or type(n.name)~='string' then col.invalid=true; return col end
            local mok,m=pcall(access.has_metadata,p); local pok,pr=pcall(access.is_protected,p,terrain.owner)
            local tok,t=pcall(has_timer,p)
            if not mok or type(m)~='boolean' or not pok or type(pr)~='boolean' or not tok or type(t)~='boolean' then col.invalid=true; return col end
            local cok,c=pcall(classify,n,m)
            if not cok or type(c)~='table' or c.kind=='unknown' then col.invalid=true; return col end
            col.nodes[y]={x=x,y=y,z=z,name=n.name,param2=n.param2 or 0,kind=c.kind,material=c.material,
                has_metadata=m,protected=pr,has_timer=t}
        end
        local ok,light=pcall(access.get_natural_light,{x=x,y=b.max_y,z=z},0.5)
        if not ok or light~=15 or col.nodes[b.max_y].kind~='air' then col.invalid=true; return col end
        for y=b.max_y,b.min_y,-1 do
            local n=col.nodes[y]
            if n.kind~='air' then col.top=y; break end
        end
        return col
    end
    local function clear(n) return n and n.kind=='air' and not n.protected and not n.has_metadata and not n.has_timer end
    local function safe(n) return n and not n.protected and not n.has_metadata and not n.has_timer end
    local function water(c,w)
        local n=c.nodes[w]
        return not c.invalid and c.top==w and n and n.name=='mcl_core:water_source' and safe(n)
            and clear(c.nodes[w+1]) and clear(c.nodes[w+2]) and clear(c.nodes[w+3]) and clear(c.nodes[w+4])
    end
    local function land(c,w)
        if c.invalid or not c.top then return false end
        local y=c.top; local n=c.nodes[y]
        return (y==w or y==w+1) and n.kind=='natural' and safe(n)
            and safe(c.nodes[y-1]) and c.nodes[y-1].kind=='natural'
            and clear(c.nodes[y+1]) and clear(c.nodes[w+2]) and clear(c.nodes[w+3]) and clear(c.nodes[w+4])
    end
    local function run()
        for _,s in ipairs(sites) do
            local dx,dz,h=s.dx or dx,s.dz or dz,s.heading or h
            local lx,lz=-dz,dx
            coroutine.yield('work')
            if state.metrics.sites>=MAX_SITES or #state.candidates>=MAX_RESULTS then break end
            state.metrics.sites=state.metrics.sites+1
            -- Largest possible rectangle is rows 0..17, width nine.
            local inside=true
            for _,row in ipairs({s.direct and 2 or 0,s.direct and 19 or 17}) do for _,side in ipairs({-4,4}) do
                local x,z=s.x+dx*row+lx*side,s.z+dz*row+lz*side
                if x<b.min_x or x>b.max_x or z<b.min_z or z>b.max_z then inside=false end
            end end
            if inside then
                local function at(row,side) return column(s.x+dx*row+lx*side,s.z+dz*row+lz*side) end
                local w
                for row=s.direct and 2 or 1,4 do for side=-1,1 do
                    local c=at(row,side); local n=c.top and c.nodes[c.top]
                    if n and n.name=='mcl_core:water_source' then w=c.top; break end
                end if w then break end end
                if w and w+4<=b.max_y and (not s.direct or w==endpoint.y or w==endpoint.y-1) then
                    local valid=true
                    if not s.direct then for side=-1,1 do if not land(at(0,side),w) then valid=false end end end
                    local k
                    if valid then for row=s.direct and 2 or 1,4 do
                        local full=true
                        for side=-1,1 do local c=at(row,side)
                            if not water(c,w) then full=false; if not land(c,w) then valid=false end end
                        end
                        if full then k=row; break end
                        if not valid then break end
                    end end
                    local broad
                    if k and valid then
                        for start=k,k+(s.direct and 2 or 0) do
                            local all=true
                            for row=start,start+13 do for side=-4,4 do
                                if not water(at(row,side),w) then all=false; break end
                            end if not all then break end end
                            if all then broad=start; break end
                        end
                        if broad then
                            for row=k,broad-1 do for side=-1,1 do
                                if not water(at(row,side),w) then valid=false end
                            end end
                        else valid=false end
                    else valid=false end
                    if valid then
                        local observations={}
                        for row=s.direct and 2 or 0,broad+13 do for side=-4,4 do
                            if row>=broad or math.abs(side)<=1 then
                                local c=at(row,side)
                                for y=b.min_y,b.max_y do
                                    coroutine.yield('work')
                                    observations[#observations+1]=copy(c.nodes[y])
                                end
                            end
                        end end
                        state.candidates[#state.candidates+1]={version=s.direct and 2 or 1,deck_start_row=s.direct and 2 or nil,broad_water_row=s.direct and broad or nil,material='mcl_core:wood',landing={x=s.x,y=s.direct and endpoint.y or w+1,z=s.z},
                            direction={x=dx,z=dz},arrival_heading=h,water_y=w,deck_y=w+1,first_water_row=k,
                            length=k+10,width=3,forward=s.forward,lateral=s.lateral,observations=observations}
                    end
                end
            end
        end
        state.status='succeeded'
    end
    local co=coroutine.create(run)
    function state:step(max_work)
        if self.status~='running' then return self end
        if not integer(max_work) or max_work<1 then self.status='failed'; self.error={code='invalid_config',reason='invalid slice'}; shared.cache={}; shared.active=false; return self end
        for _=1,max_work do
            local ok,why=coroutine.resume(co)
            if not ok then self.status='failed'; self.error={code=why:find('observation_budget',1,true) and 'observation_budget' or 'inspection_failed',reason=tostring(why)}; break end
            if coroutine.status(co)=='dead' then break end
        end
        if self.status~='running' then
            if self.status=='failed' then shared.cache={} end
            shared.active=false
        end
        return self
    end
    function state:cancel()
        if self.status=='running' then
            self.status='failed'; self.error={code='cancelled',reason='discovery cancelled'}
            -- A suspended column may be incomplete; never reuse it.
            shared.cache={}
            shared.active=false
        end
        return self
    end
    return state
end
return dock
