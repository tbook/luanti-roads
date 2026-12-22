-- SPDX-License-Identifier: GPL-3.0-or-later
-- Read-only terminal dock discovery. Call step from the caller's existing
-- scheduled work loop; no mapblocks are loaded or emerged here.
local dock = {}
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
local MAX_OBSERVATIONS, MAX_SITES, MAX_RESULTS = 200000, 256, 3
local BOAT_REACH, BOAT_CELLS, FLOOD_RADIUS = 32, 1500, 96
local STEPS4={{1,0},{-1,0},{0,1},{0,-1}}
local DIRS8={[0]={1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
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

-- The completed survey (terrain.get_column) only prefilters sites. Surviving
-- sites are read live, each column from the top of the bounds down to one node
-- below the water level, and yielded before every read. Metadata, timer and
-- protection are captured alongside exact node identity for later composition
-- and stale-plan validation. Unknown values fail closed.
function dock.new(terrain, endpoint, outward, access, classify, has_timer, cycle, patch)
    if type(terrain)~='table' or type(terrain.bounds)~='table' or type(terrain.owner)~='string' or type(terrain.get_column)~='function'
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
    local state={status='running',truncated=false,candidates={},
        metrics={sites=0,observations=0,columns=0,truncated=false,considered=0,survey_rejected=0,boat_rejected=0,deferred=0,survey_columns=0,reasons={}}}
    local M=state.metrics
    local cache=shared.cache
    shared.active=true

    -- Survey view. A completed survey column is only a prefilter: it can reject a
    -- site but never approves one. Each uncached lookup costs a work unit, since
    -- the survey copies the column it returns. Unknown, masked, outside or
    -- unexpected columns are false.
    local view={}
    local function survey(x,z)
        local key=x..':'..z
        local v=view[key]
        if v~=nil then return v end
        coroutine.yield('work')
        M.survey_columns=M.survey_columns+1
        v=false
        local ok,c=pcall(terrain.get_column,x,z)
        if ok and type(c)=='table' then
            if c.status=='water' then
                local f=type(c.blockers)=='table' and c.blockers[1]
                if type(f)=='table' and f.material=='mcl_core:water_source' and integer(f.y) then v={w=f.y} end
            elseif c.status=='ok' and integer(c.ground_y) and type(c.band)=='table' then
                v={g=c.ground_y,band=c.band}
            else
                -- Frozen water is not dockable; it is only counted as its own reason.
                local f=type(c.blockers)=='table' and c.blockers[1]
                if type(f)=='table' and f.material=='mcl_core:ice' then v={ice=true} end
            end
        end
        view[key]=v
        return v
    end
    local function surveyed_water(x,z,w) local c=survey(x,z); return c and c.w==w or false end
    local function frozen(x,z) local c=survey(x,z); return c and c.ice or false end
    -- Same conditions as the live land check: natural ground at the water level
    -- or one above, natural support, and clear air up to water level + 4.
    local function surveyed_land(x,z,w)
        local c=survey(x,z)
        if not c or not c.g or (c.g~=w and c.g~=w+1) then return false end
        local band=c.band
        if type(band[0])~='table' or band[0].kind~='natural' or type(band[-1])~='table' or band[-1].kind~='natural' then return false end
        for o=1,w+4-c.g do if type(band[o])~='table' or band[o].kind~='air' then return false end end
        return true
    end

    -- Boat water rule (survey data only): from the start cell, walk 4-connected
    -- cells whose whole 3x3 neighbourhood is surveyed source water at level w.
    -- Pass at BOAT_REACH nodes of straight-line distance; fail after
    -- BOAT_CELLS visited cells or when the cells run out. Farthest cell first.
    local open_cells={}
    local function open(x,z,w)
        local key=x..':'..z..':'..w
        local v=open_cells[key]
        if v==nil then
            v=true
            for a=-1,1 do for c=-1,1 do if v and not surveyed_water(x+a,z+c,w) then v=false end end end
            open_cells[key]=v
        end
        return v
    end
    local function boat(x0,z0,w)
        if not open(x0,z0,w) then return false end
        local buckets,seen,top,visited={[0]={{x0,z0}}},{[x0..':'..z0]=true},0,0
        while top>=0 do
            local q=buckets[top]
            local p=q and table.remove(q)
            if not p then top=top-1
            else
                visited=visited+1
                coroutine.yield('work')
                if top>=BOAT_REACH then return true end
                if visited>=BOAT_CELLS then return false end
                for _,d in ipairs(STEPS4) do
                    local x,z=p[1]+d[1],p[2]+d[2]
                    local key=x..':'..z
                    if not seen[key] and open(x,z,w) then
                        seen[key]=true
                        local r=math.floor(math.sqrt((x-x0)^2+(z-z0)^2))
                        buckets[r]=buckets[r] or {}
                        buckets[r][#buckets[r]+1]={x,z}
                        if r>top then top=r end
                    end
                end
            end
        end
        return false
    end

    -- Reachability ordering (never qualification): flood the surveyed
    -- four-node lattice from the endpoint in 45 degree steps with grade at most
    -- 1:4, never directly backwards and at most 8 nodes behind the endpoint.
    -- A landing is easy to reach when it can be entered along its own heading.
    local arrivals
    local function flood()
        arrivals={}
        local sh=type(patch)=='table' and integer(patch.heading) and patch.heading>=0 and patch.heading<=7 and patch.heading or nil
        local queue,seen,head={{endpoint.x,endpoint.z,sh,endpoint.y}},{},1
        local px,pz=DIRS8[h][1],DIRS8[h][2]
        while queue[head] do
            local x,z,hh,y=queue[head][1],queue[head][2],queue[head][3],queue[head][4]
            head=head+1
            coroutine.yield('work')
            for turn=sh and hh and -1 or 0,sh and hh and 1 or 7 do
                local nh=((hh or 0)+turn)%8
                local nx,nz=x+4*DIRS8[nh][1],z+4*DIRS8[nh][2]
                local key=nx..':'..nz..':'..nh
                if not seen[key] and (nh-h+3)%8<=6 and (nx-endpoint.x)*px+(nz-endpoint.z)*pz>=-8
                    and math.abs(nx-endpoint.x)<=FLOOD_RADIUS and math.abs(nz-endpoint.z)<=FLOOD_RADIUS
                    and nx>=b.min_x and nx<=b.max_x and nz>=b.min_z and nz<=b.max_z then
                    local c=survey(nx,nz)
                    if c and c.g and math.abs(c.g-y)<=1 then
                        seen[key]=true
                        queue[#queue+1]={nx,nz,nh,c.g}
                        if nh%2==0 then arrivals[key]=arrivals[key] or {}; arrivals[key][y]=true end
                    end
                end
            end
        end
    end
    local function reachable(x,z,heading,deck)
        if not arrivals then flood() end
        local a=arrivals[x..':'..z..':'..heading]
        return a~=nil and (a[deck-1] or a[deck] or a[deck+1]) or false
    end

    -- Live verification of one column, top of the bounds down to water_y-1,
    -- stopping at the first bad node. role is 'water' or 'land' as the survey
    -- predicted; the live nodes must agree. Everything is exact as before:
    -- node identity, metadata, timer, protection, air up to the top, support and
    -- full natural light at the top. Any nil, error or unknown fails closed.
    local function clear(n) return n.kind=='air' and not n.protected and not n.has_metadata and not n.has_timer end
    local function safe(n) return not n.protected and not n.has_metadata and not n.has_timer end
    local function live(x,z,role,w)
        -- Cached lookups also consume a work unit; otherwise a large run of
        -- already inspected columns could monopolize one scheduler callback.
        coroutine.yield('work')
        local key=x..':'..z..':'..role..':'..w
        local hit=cache[key]
        if hit~=nil then return hit or nil end
        local nodes,top,bad={},nil,false
        for y=b.max_y,w-1,-1 do
            if shared.observations>=MAX_OBSERVATIONS then error('observation_budget: dock observation budget exhausted',0) end
            coroutine.yield('read')
            M.observations=M.observations+1
            shared.observations=shared.observations+1
            local p={x=x,y=y,z=z}
            local ok,n=pcall(access.get_node,p)
            if not ok or type(n)~='table' or type(n.name)~='string' then bad=true; break end
            local mok,m=pcall(access.has_metadata,p); local pok,pr=pcall(access.is_protected,p,terrain.owner)
            local tok,t=pcall(has_timer,p)
            if not mok or type(m)~='boolean' or not pok or type(pr)~='boolean' or not tok or type(t)~='boolean' then bad=true; break end
            local cok,c=pcall(classify,n,m)
            if not cok or type(c)~='table' or c.kind=='unknown' then bad=true; break end
            local node={x=x,y=y,z=z,name=n.name,param2=n.param2 or 0,kind=c.kind,material=c.material,
                has_metadata=m,protected=pr,has_timer=t}
            nodes[y]=node
            if not top then
                if node.kind=='air' then
                    if not clear(node) then bad=true; break end
                else
                    top=y
                    if role=='water' then
                        if y~=w or node.name~='mcl_core:water_source' or not safe(node) then bad=true; break end
                    elseif (y~=w and y~=w+1) or node.kind~='natural' or not safe(node) then bad=true; break end
                end
            elseif role=='land' and y==top-1 and (node.kind~='natural' or not safe(node)) then bad=true; break end
        end
        if not bad and not top then bad=true end
        if not bad then
            local ok,light=pcall(access.get_natural_light,{x=x,y=b.max_y,z=z},0.5)
            if not ok or light~=15 then bad=true end
        end
        if bad then cache[key]=false; return nil end
        M.columns=M.columns+1
        cache[key]=nodes
        return nodes
    end

    -- Survey-only geometry of one site: returns w, first water row and broad
    -- water row, or nil. Mirrors the live rules of the original search.
    -- A rejection returns nil and the reason, counted in metrics.reasons.
    local function shape(s,dx,dz,lx,lz)
        local function pos(row,side) return s.x+dx*row+lx*side,s.z+dz*row+lz*side end
        local function wet(row,side,w) local x,z=pos(row,side); return surveyed_water(x,z,w) end
        local function dry(row,side,w) local x,z=pos(row,side); return surveyed_land(x,z,w) end
        local first=s.direct and 2 or 1
        local w,ice
        for row=first,4 do for side=-1,1 do
            local x,z=pos(row,side); local c=survey(x,z)
            if c and c.w then w=c.w; break end
            ice=ice or c and c.ice
        end if w then break end end
        if not w then return nil,ice and 'frozen' or 'no_water' end
        if w+4>b.max_y or (s.direct and w~=endpoint.y and w~=endpoint.y-1) then return nil,'water_level' end
        if not s.direct then for side=-1,1 do if not dry(0,side,w) then return nil,'landing' end end end
        local k
        for row=first,4 do
            local full=true
            for side=-1,1 do
                if not wet(row,side,w) then
                    full=false
                    if not dry(row,side,w) then return nil,'shore' end
                end
            end
            if full then k=row; break end
        end
        if not k then return nil,'shore' end
        local broad
        for start=k,k+(s.direct and 2 or 0) do
            local all=true
            for row=start,start+13 do for side=-4,4 do
                if not wet(row,side,w) then all=false; ice=ice or frozen(pos(row,side)); break end
            end if not all then break end end
            if all then broad=start; break end
        end
        if not broad then return nil,ice and 'frozen' or 'narrow_water' end
        for row=k,broad-1 do for side=-1,1 do if not wet(row,side,w) then return nil,'narrow_water' end end end
        return w,k,broad
    end

    -- Live check of a surveyed site. Returns a candidate or nil.
    local function verify(s,dx,dz,h,w,k,broad)
        local lx,lz=-dz,dx
        M.sites=M.sites+1
        local columns={}
        for row=s.direct and 2 or 0,broad+13 do for side=-4,4 do
            if row>=broad or math.abs(side)<=1 then
                local x,z=s.x+dx*row+lx*side,s.z+dz*row+lz*side
                local v=survey(x,z)
                local role=v and v.w==w and 'water' or 'land'
                local nodes=live(x,z,role,w)
                if not nodes then return nil end
                columns[#columns+1]=nodes
            end
        end end
        local observations={}
        for _,nodes in ipairs(columns) do
            for y=b.max_y,w-1,-1 do
                coroutine.yield('work')
                observations[#observations+1]=copy(nodes[y])
            end
        end
        local c={version=s.direct and 2 or 1,deck_start_row=s.direct and 2 or nil,broad_water_row=s.direct and broad or nil,material='mcl_core:wood',
            landing={x=s.x,y=s.direct and endpoint.y or w+1,z=s.z},direction={x=dx,z=dz},arrival_heading=h,water_y=w,deck_y=w+1,
            first_water_row=k,length=k+10,width=3,forward=s.forward,lateral=s.lateral,observations=observations}
        return c
    end

    local function run()
        local deferred={}
        local function accept(c) state.candidates[#state.candidates+1]=c end
        local function room() return M.sites<MAX_SITES and #state.candidates<MAX_RESULTS end
        for _,s in ipairs(sites) do
            local dx,dz,hd=s.dx or dx,s.dz or dz,s.heading or h
            local lx,lz=-dz,dx
            coroutine.yield('work')
            if not room() then break end
            M.considered=M.considered+1
            -- Largest possible rectangle is rows 0..17, width nine.
            local inside=true
            for _,row in ipairs({s.direct and 2 or 0,s.direct and 19 or 17}) do for _,side in ipairs({-4,4}) do
                local x,z=s.x+dx*row+lx*side,s.z+dz*row+lz*side
                if x<b.min_x or x>b.max_x or z<b.min_z or z>b.max_z then inside=false end
            end end
            if not inside then M.reasons.outside=(M.reasons.outside or 0)+1
            else
                local w,k,broad=shape(s,dx,dz,lx,lz)
                if not w then
                    M.survey_rejected=M.survey_rejected+1
                    M.reasons[k]=(M.reasons[k] or 0)+1
                else
                    -- Two rows past the tip (deck rows 0..length-1).
                    local length=k+10
                    if not boat(s.x+dx*(length+1),s.z+dz*(length+1),w) then M.boat_rejected=M.boat_rejected+1
                    elseif not s.direct and not reachable(s.x,s.z,hd,w+1) then
                        M.deferred=M.deferred+1
                        deferred[#deferred+1]={s=s,dx=dx,dz=dz,h=hd,w=w,k=k,broad=broad}
                    else
                        local c=verify(s,dx,dz,hd,w,k,broad)
                        if c then accept(c) end
                    end
                end
            end
        end
        -- Landings needing a long loop are tried last, in the same order.
        for _,d in ipairs(deferred) do
            coroutine.yield('work')
            if not room() then break end
            local c=verify(d.s,d.dx,d.dz,d.h,d.w,d.k,d.broad)
            if c then accept(c) end
        end
        state.status='succeeded'
    end
    local co=coroutine.create(run)
    function state:step(max_work)
        if self.status~='running' then return self end
        if not integer(max_work) or max_work<1 then self.status='failed'; self.error={code='invalid_config',reason='invalid slice'}; shared.cache={}; shared.active=false; return self end
        for _=1,max_work do
            local ok,why=coroutine.resume(co)
            if not ok then
                local budget=tostring(why):find('observation_budget',1,true)
                if budget and #self.candidates>0 then
                    -- Sites already found are kept; the result says it was cut short.
                    self.status='succeeded'; self.truncated=true; self.metrics.truncated=true
                else
                    self.status='failed'; self.error={code=budget and 'observation_budget' or 'inspection_failed',reason=tostring(why)}
                end
                break
            end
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
