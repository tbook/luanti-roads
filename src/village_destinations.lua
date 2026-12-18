-- SPDX-License-Identifier: GPL-3.0-or-later
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
-- Roads destination attachment for published Living Villages records.
local destinations = {}
local KIND = "village"
local MAX_BUILDING_SAMPLES = 21
local MAX_CANDIDATES = MAX_BUILDING_SAMPLES * 4 * 3
local function err(code, reason, extra)
    local r = extra or {}; r.code = code; r.reason = reason; return nil, r
end
local function copy(v)
    if type(v) ~= "table" then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local function digest(record)
    return tostring(record.revision) .. ":" .. record.bell.x .. ":" .. record.bell.y .. ":" .. record.bell.z
end
local function inside(r, p)
    return p.x >= r.minp.x and p.x <= r.maxp.x and p.y >= r.minp.y and p.y <= r.maxp.y
        and p.z >= r.minp.z and p.z <= r.maxp.z
end
local function inside_horizontal(r,p)
    return p.x>=r.minp.x and p.x<=r.maxp.x and p.z>=r.minp.z and p.z<=r.maxp.z
end
local function near_rect(r, x, z, margin)
    return x >= r.minp.x-margin and x <= r.maxp.x+margin and z >= r.minp.z-margin and z <= r.maxp.z+margin
end

function destinations.claim_id(id, endpoint)
    return "village:" .. id .. "/arrival:" .. endpoint.x .. ":" .. endpoint.y .. ":" .. endpoint.z
end

function destinations.new(ops)
    local self, adapter = {}, ops.villages
    local present = ops.present or function() return adapter:present() end
    -- Optional ops.slots(record_id) -> roads the village already carries (incoming
    -- arrivals plus departures), or nil plus an error. A village carries at most
    -- ops.max_roads (default 2); a full or unreadable one is not a destination (#113).
    function self.unavailable(d)
        if not ops.slots then return nil end
        local used = ops.slots(d.id)
        if used == nil then return "village_slots_unknown" end
        if used >= (ops.max_roads or 2) then return "village_full" end
        return nil
    end
    local provider = {}
    function provider:nearby(pos, radius, limit)
        local records, info = adapter:nearby({x=pos.x,y=pos.y,z=pos.z}, math.min(radius, 512), math.min(limit, 50))
        if not records then return nil, info end
        local items = {}
        for _, r in ipairs(records) do
            local dx,dz=r.bell.x-pos.x,r.bell.z-pos.z
            local direction
            if math.abs(dx)>=math.abs(dz) then direction={x=dx>=0 and 1 or -1,z=0}
            else direction={x=0,z=dz>=0 and 1 or -1} end
            items[#items+1] = {version=1,kind=KIND,id=r.id,approach_id="arrival:"..r.bell.x..":"..r.bell.y..":"..r.bell.z,
                position=copy(r.bell),direction=direction,revision=digest(r)}
        end
        return {items=items,truncation=info.truncation,skipped=info.skipped or 0}
    end
    self.providers = setmetatable({}, {__index=function(_, kind) if kind==KIND and present() then return provider end end})

    local function protected(p)
        if type(ops.access.is_protected) ~= "function" then return true end
        local ok, value = pcall(ops.access.is_protected,p,ops.owner)
        return not ok or value ~= false
    end
    local function fresh(d)
        local r, why = adapter:get(d.id)
        if not r then return nil, {code="stale_destination",reason="village is no longer eligible: "..tostring(why.reason)} end
        if digest(r) ~= d.revision or d.approach_id ~= "arrival:"..r.bell.x..":"..r.bell.y..":"..r.bell.z then
            return err("stale_destination", "the published village record changed")
        end
        return r
    end
    local function rects(r)
        local out={}; for _,b in ipairs(r.buildings) do out[#out+1]=b.bounds end; return out
    end
    local function clear_endpoint(terrain, x, z)
        return ops.ground.clear({access = ops.access, surface = ops.surface, protected = protected}, terrain, x, z)
    end
    local function walking_patch(terrain,x,z,y)
        local dirs={{0,-1},{-1,0},{1,0},{0,1}}
        local patches={}
        for _,d in ipairs(dirs) do
            -- Keep the check beyond the rasterized road edge so it remains
            -- an external walking patch after construction.
            local px,pz=x+2*d[1],z+2*d[2]
            local col=terrain.get_column(px,pz)
            if type(col)=="table" and col.status=="ok" and col.ground_y==y then
                local top={x=px,y=col.ground_y,z=pz}
                local floor=ops.access.get_node(top); local kind=floor and ops.surface.classify(floor,false)
                local clear=true
                if not kind or kind.kind~="natural" or protected(top) then clear=false end
                for dy=1,3 do
                    local q={x=px,y=col.ground_y+dy,z=pz}; local n=ops.access.get_node(q)
                    if not n or n.name~="air" or protected(q) then clear=false end
                end
                local support={x=px,y=col.ground_y-1,z=pz}; local n=ops.access.get_node(support)
                local below=n and ops.surface.classify(n,false)
                if not below or below.kind~="natural" or protected(support) then clear=false end
                if clear then patches[#patches+1]={x=px,y=col.ground_y,z=pz} end
            end
        end
        return patches
    end
    local attachment={}
    function attachment:resolve(d, ctx)
        if d.kind~=KIND then return err("attachment_unsupported","not a Living Villages destination") end
        local r, why=fresh(d); if not r then return nil,why end
        local rev=digest(r); local resolved={revision=rev}
        local chosen_patch=nil
        local patches={}
        function resolved.recheck(_, current)
            local current_record, e=fresh(current); if not current_record then return nil,e end
            return true
        end
        resolved.goal={x=r.bell.x,z=r.bell.z}
        function resolved.wrap_terrain(_, terrain)
            local boxes=rects(r); local wrapped={}; for k,v in pairs(terrain) do wrapped[k]=v end
            local prior=terrain.get_column
            wrapped.get_column=function(x,z)
                for _,b in ipairs(boxes) do if near_rect(b,x,z,0) then return {status="structure",reason="Living Villages building exclusion"} end end
                return prior(x,z)
            end
            return wrapped
        end
        if ctx.mode~="final" then
            function resolved.guard(_,plan)
                local current,e=fresh(d); if not current then return "fail",e end
                for _,p in ipairs(plan.writes or {}) do for _,b in ipairs(current.buildings) do
                    if inside(b.bounds,p) then return "fail",{code="village_conflict",reason="road write intersects a published building exclusion",position=copy(p)} end
                end end
                return "ok"
            end
            return resolved
        end
        -- Bounded, stable frontage selection. Candidate points lie at most six
        -- horizontal nodes from a building bound and within the published extent
        -- plus eight nodes. The bell supplies the tie-breaking bearing.
        function resolved.endpoint(_, terrain, context)
            local boxes=rects(r); local candidates={}
            local ex=r.extent
            local function add(x,z)
                if #candidates>=MAX_CANDIDATES then return end
                for _,b in ipairs(boxes) do if x>=b.minp.x and x<=b.maxp.x and z>=b.minp.z and z<=b.maxp.z then return end end
                if x<ex.minp.x-8 or x>ex.maxp.x+8 or z<ex.minp.z-8 or z>ex.maxp.z+8 then return end
                local dx,dz=x-r.bell.x,z-r.bell.z
                candidates[#candidates+1]={x=x,z=z,dist=dx*dx+dz*dz}
            end
            local count=#boxes
            local sample_count=math.min(count,MAX_BUILDING_SAMPLES)
            for i=1,sample_count do
                local index=sample_count==1 and 1 or math.floor((i-1)*(count-1)/(sample_count-1))+1
                local b=boxes[index]
                local mx=math.floor((b.minp.x+b.maxp.x)/2+0.5)
                local mz=math.floor((b.minp.z+b.maxp.z)/2+0.5)
                for _,side in ipairs({{0,-1},{0,1},{-1,0},{1,0}}) do
                    for _,distance in ipairs({1,3,6}) do
                        if side[1]==0 then
                            add(mx,side[2]<0 and b.minp.z-distance or b.maxp.z+distance)
                        else
                            add(side[1]<0 and b.minp.x-distance or b.maxp.x+distance,mz)
                        end
                    end
                end
            end
            -- #113: keep an arrival off a side that already carries a departure or arrival, and prefer the side
            -- facing the incoming road. Both only reorder; they never remove a candidate.
            local function side_of(x,z)
                local dx,dz=x-r.bell.x,z-r.bell.z
                if math.abs(dx)>=math.abs(dz) then return dx>=0 and "E" or "W" end
                return dz>=0 and "N" or "S"
            end
            -- Sides carrying a departure or another arrival are tried last.
            local avoid={}
            if ops.slots then
                local used,info=ops.slots(r.id)
                if used and type(info)=="table" then
                    for letter in pairs(info.served or {}) do avoid[letter]=true end
                    for _,claim in ipairs(info.claims or {}) do
                        local cx,cz=tostring(claim.id):match("/arrival:(%-?%d+):%-?%d+:(%-?%d+)$")
                        if cx then avoid[side_of(tonumber(cx),tonumber(cz))]=true end
                    end
                end
            end
            local prefer=context.start and side_of(context.start.x,context.start.z)
            for _,c in ipairs(candidates) do
                local side=side_of(c.x,c.z)
                c.rank=(avoid[side] and 2 or 0)+(side==prefer and 0 or 1)
            end
            table.sort(candidates,function(a,b)
                if a.rank~=b.rank then return a.rank<b.rank end
                return a.dist==b.dist and (a.x==b.x and a.z<b.z or a.x<b.x) or a.dist<b.dist
            end)
            for _,p in ipairs(candidates) do
                local sx=context.start.x+4*math.floor((p.x-context.start.x)/4+0.5)
                local sz=context.start.z+4*math.floor((p.z-context.start.z)/4+0.5)
                local goal
                -- Snapping to the road grid must not carry the endpoint into a building.
                local snapped_in=false
                for _,b in ipairs(boxes) do if near_rect(b,sx,sz,0) then snapped_in=true; break end end
                if not snapped_in and (sx-p.x)^2+(sz-p.z)^2<=8 then goal=clear_endpoint(terrain,sx,sz) end
                if goal then
                    local dx,dz=r.bell.x-sx,r.bell.z-sz
                    local dirs={{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
                    local bearing,best=0,-math.huge
                    for i,v in ipairs(dirs) do local score=dx*v[1]+dz*v[2]; if score>best then bearing,best=i-1,score end end
                    local choices=walking_patch(terrain,sx,sz,goal.resolved.y)
                    if #choices>0 then
                        patches=choices
                        local patch=choices[1]
                        chosen_patch=copy(patch)
                        return {goal=goal,headings={(bearing+7)%8,bearing,(bearing+1)%8},walking_patch=patch,
                            claims={{id=destinations.claim_id(r.id,goal.resolved),kind="village_arrival",side="destination"}}}
                    end
                end
            end
            return err("blocked_destination","no clear supported village frontage was found within the bounded arrival area")
        end
        function resolved.verify(_, result)
            local current, e=fresh(d); if not current then return nil,e end
            local endpoint=result.endpoint
            if type(endpoint)~="table" or not near_rect(current.extent,endpoint.x,endpoint.z,8) then
                return err("attachment_unverified","arrival endpoint is outside the village arrival area")
            end
            for _,b in ipairs(current.buildings) do
                if inside_horizontal(b.bounds,endpoint) then return err("attachment_unverified","arrival endpoint enters a building exclusion") end
            end
            local w=chosen_patch
            if type(w)~="table" or math.abs(w.x-endpoint.x)+math.abs(w.z-endpoint.z)~=2 then
                return err("attachment_unverified","the arrival has no adjacent walking patch")
            end
            if ops.load then ops.load({x=w.x,y=w.y-1,z=w.z},{x=w.x,y=w.y+3,z=w.z}) end
            local middle={x=(w.x+endpoint.x)/2,y=w.y,z=(w.z+endpoint.z)/2}
            local mid=ops.access.get_node(middle)
            if not mid or not materials.is_default_full(mid.name) or protected(middle) then
                return err("attachment_unverified","the walking patch has no level road connection",{position=middle})
            end
            local floor=ops.access.get_node(w); local floor_kind=floor and ops.surface.classify(floor,false)
            if not floor_kind or floor_kind.kind~="natural" or protected(w) then
                return err("attachment_unverified","the adjacent walking surface is missing, changed or protected",{position=w})
            end
            for dy=1,3 do
                local q={x=w.x,y=w.y+dy,z=w.z}; local n=ops.access.get_node(q)
                if not n or n.name~="air" or protected(q) then return err("attachment_unverified","the adjacent walking space is obstructed or protected",{position=q}) end
            end
            local support={x=w.x,y=w.y-1,z=w.z}; local n=ops.access.get_node(support)
            local support_kind=n and ops.surface.classify(n,false)
            if not support_kind or support_kind.kind~="natural" or protected(support) then
                return err("attachment_unverified","the adjacent walking support is missing, changed or protected",{position=support})
            end
            local p={x=endpoint.x,y=endpoint.y,z=endpoint.z}
            local top=ops.access.get_node(p)
            if not top or not materials.is_default_road(top.name) or protected(p) then
                return err("attachment_unverified","arrival surface is missing, changed or protected")
            end
            for dy=1,3 do
                local q={x=p.x,y=p.y+dy,z=p.z}; local n=ops.access.get_node(q)
                if not n or n.name~="air" or protected(q) then return err("attachment_unverified","arrival headroom is obstructed or protected",{position=q}) end
            end
            local support={x=p.x,y=p.y-1,z=p.z}; local n=ops.access.get_node(support)
            local kind=n and ops.surface.classify(n,false)
            if not kind or kind.kind~="natural" or protected(support) then
                return err("attachment_unverified","arrival support is missing, changed or protected",{position=support})
            end
            return true
        end
        function resolved.guard(_, plan)
            local current,e=fresh(d); if not current then return "fail",e end
            if not chosen_patch then return "fail",{code="stale_destination",reason="the village arrival patch was not selected"} end
            local endpoint=plan.endpoints and plan.endpoints.goal and plan.endpoints.goal.resolved
            if not endpoint then return "fail",{code="village_conflict",reason="arrival endpoint is missing"} end
            local p
            for _,candidate in ipairs(patches) do
                local mx,mz=(candidate.x+endpoint.x)/2,(candidate.z+endpoint.z)/2
                local connected,overlap=false,false
                for _,w in ipairs(plan.writes or {}) do
                    if w.x==candidate.x and w.z==candidate.z then overlap=true end
                    if w.x==mx and w.z==mz and w.y==candidate.y and w.kind=="road" and not w.name then connected=true end
                end
                if candidate.y==endpoint.y and connected and not overlap then p=candidate; break end
            end
            if not p then return "fail",{code="village_conflict",reason="road does not connect to a clear walking patch"} end
            chosen_patch=copy(p)
            if ops.load then ops.load({x=p.x,y=p.y-1,z=p.z},{x=p.x,y=p.y+3,z=p.z}) end
            local col=ops.access.get_node(p); local col_kind=col and ops.surface.classify(col,false)
            if not col_kind or col_kind.kind~="natural" or protected(p) then
                return "fail",{code="stale_destination",reason="the adjacent village walking surface changed or became protected",position=copy(p)}
            end
            for dy=1,3 do
                local q={x=p.x,y=p.y+dy,z=p.z}; local n=ops.access.get_node(q)
                if not n or n.name~="air" or protected(q) then
                    return "fail",{code="stale_destination",reason="the adjacent village walking space changed or became protected",position=q}
                end
            end
            local support={x=p.x,y=p.y-1,z=p.z}; local sn=ops.access.get_node(support)
            local sk=sn and ops.surface.classify(sn,false)
            if not sk or sk.kind~="natural" or protected(support) then
                return "fail",{code="stale_destination",reason="the adjacent village walking support changed or became protected",position=support}
            end
            for _,p in ipairs(plan.writes or {}) do for _,b in ipairs(current.buildings) do
                if inside(b.bounds,p) then return "fail",{code="village_conflict",reason="road write intersects a published building exclusion",position=copy(p)} end
            end end
            return "ok"
        end
        return resolved
    end
    self.attachments={[KIND]=attachment}
    return self
end
return destinations
