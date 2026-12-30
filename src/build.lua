-- SPDX-License-Identifier: GPL-3.0-or-later
-- Load existing mapblocks in small batches, then validate and write without yielding.
local build={}
local seam,raster,dock_geometry,bridge_geometry
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
local tracks=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/track.lua')
-- Two-node plants cleared as a pair. Keys are canonical materials (surface.lua).
local TALL_TOP={['mcl_flowers:double_fern']='mcl_flowers:double_fern_top',
    ['mcl_flowers:double_grass']='mcl_flowers:double_grass_top'}
-- Best-effort removal of trunk nodes left floating above a built column. Runs
-- after all planned writes (builds do not roll back, so there is nothing to
-- record); any unloaded, protected, metadata-bearing or failing node ends the
-- column silently.
local MAX_EXTRA_TRUNK=8
function build.clear_trunks(plan,ops)
    local trunks=ops.trunks
    if not trunks then return 0 end
    local tops,order={},{}
    for _,p in ipairs(plan.writes) do
        if p.kind=='road' or p.kind=='air' then
            local k=p.x..':'..p.z
            local top=p.kind=='road' and p.y+3 or p.y
            if not tops[k] then tops[k]={x=p.x,z=p.z,y=top}; order[#order+1]=tops[k]
            elseif top>tops[k].y then tops[k].y=top end
        end
    end
    local removed=0
    for _,c in ipairs(order) do
        for i=1,MAX_EXTRA_TRUNK do
            local pos={x=c.x,y=c.y+i,z=c.z}
            local ok,node=pcall(ops.access.get_node,pos)
            if not ok or not node or not trunks[node.name] then break end
            local mok,meta=pcall(ops.access.has_metadata,pos)
            local pok,prot=pcall(ops.access.is_protected,pos,plan.owner)
            if not mok or meta~=false or not pok or prot~=false then break end
            if not pcall(ops.write,pos,{name='air'}) then break end
            removed=removed+1
        end
    end
    return removed
end
function build.set_seam_dependencies(s,r) seam,raster=s,r end
function build.set_dock_dependency(d) dock_geometry=d end
function build.set_bridge_dependency(b) bridge_geometry=b end
local function fail(code,reason) return {code=code,reason=reason} end
local function diagnostic_value(value)
    if value==nil then return 'unknown' end
    if type(value)=='boolean' or type(value)=='number' then return tostring(value) end
    if type(value)~='string' then return 'unreadable' end
    value=value:gsub('[^%w_:%-%.]','?')
    if #value>64 then value=value:sub(1,61)..'...' end
    return value
end
local function stale_detail(p,node,entry,meta,protected)
    local expected='expected kind='..diagnostic_value(p.kind)..' material='..diagnostic_value(p.material)
        ..' node_param2='..diagnostic_value(p.node_param2)..' protected='..diagnostic_value(p.protected)
    local actual='actual name='..diagnostic_value(node and node.name)
        ..' param2='..diagnostic_value(node and node.param2)
        ..' classification='..diagnostic_value(entry and entry.kind)
        ..' material='..diagnostic_value(entry and entry.material)
        ..' node_param2='..diagnostic_value(entry and entry.node_param2)
        ..' metadata='..diagnostic_value(meta)..' protected='..diagnostic_value(protected)
    return 'terrain, metadata, or protection changed at '..p.x..','..p.y..','..p.z..'; '..expected..'; '..actual
end
local function equal(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~='table' then return a==b end
    for k,v in pairs(a) do if not equal(v,b[k]) then return false end end
    for k in pairs(b) do if a[k]==nil then return false end end
    return true
end
local function valid_position(p)
    if type(p)~='table' then return false end
    for _,axis in ipairs({'x','y','z'}) do
        local n=p[axis]
        if type(n)~='number' or n~=n or math.abs(n)>31000 or n~=math.floor(n) then return false end
    end
    return true
end
local function dense_array(t,limit)
    if type(t)~='table' or #t>limit then return false end
    local count=0
    for k in pairs(t) do
        if type(k)~='number' or k~=math.floor(k) or k<1 or k>#t then return false end
        count=count+1
    end
    return count==#t
end
function build.validate_surface_steps(surfaces)
    for _,p in pairs(surfaces) do
        for _,d in ipairs({{1,0},{0,1}}) do
            local neighbor=surfaces[(p.x+d[1])..':'..(p.z+d[2])]
            if neighbor and math.abs(neighbor.y-p.y)>1 then return false end
        end
    end
    return true
end
-- Shaped road writes: only these node names, with these param2 values.
-- Any road family is allowed (src/road_materials.lua). Absent name means the
-- ordinary road block (param2 0).
local function write_shape_ok(p)
    if p.kind~='road' then return p.name==nil and p.param2==nil end
    if p.name==nil then return p.param2==nil end
    local param2=p.param2 or 0
    return type(param2)=='number' and param2==math.floor(param2) and materials.shape_ok(p.name,param2)
end
-- Best-effort mile marker: one post beside the road. The spot is rechecked
-- against what the survey saw; any difference, unloaded node, protection,
-- metadata, timer or write failure drops the marker and nothing else.
function build.place_marker(plan,ops)
    local m=plan.marker
    if type(m)~='table' or not valid_position(m) or type(m.name)~='string' or m.name==''
        or type(m.ground)~='table' or type(m.here)~='table' then return false end
    local ground={x=m.x,y=m.y-1,z=m.z}
    local function entry(pos)
        local node=ops.access.get_node(pos)
        if not node then return nil end
        local meta=ops.access.has_metadata(pos)
        return ops.classify(node,meta)
    end
    local g,h=entry(ground),entry(m)
    if not g or not h or g.kind~=m.ground.kind or g.material~=m.ground.material
        or h.kind~=m.here.kind or h.material~=m.here.material then return false end
    for _,pos in ipairs({ground,m}) do
        if ops.has_timer(pos)~=false or ops.access.is_protected(pos,plan.owner)~=false then return false end
    end
    return pcall(ops.write,m,{name=m.name,param2=0})
end
function build.new(plan,ops,done)
    if type(plan)~='table' or type(plan.owner)~='string' or type(plan.writes)~='table'
        or type(plan.expectations)~='table' then
        return nil,fail('build_failed','invalid construction plan')
    end
    if #plan.writes>10000 or #plan.expectations>50000 then
        return nil,fail('write_budget','construction exceeds the 10,000-write or 50,000-node inspection limit')
    end
    for _,p in ipairs(plan.writes) do
        -- A local path (#249) is a version 1 plan laid in path blocks on level ground (src/local_path.lua).
        local path_block=plan.version==1 and type(plan.local_path)=='table' and type(p)=='table'
            and p.kind=='road' and p.name=='mcl_core:grass_path' and p.param2==0
        if type(p)~='table' or not (path_block or write_shape_ok(p)) then
            return nil,fail('build_failed','invalid road shape or write')
        end
    end
    if plan.version~=5 and (plan.bridge~=nil or (type(plan.request)=='table' and plan.request.bridge~=nil)) then
        return nil,fail('build_failed','bridge requires version 5')
    end
    -- Version 6 is a track (#177): a one-node-wide path plus the ordinary road that resumes after it.
    local tracked=plan.version==6
    if not tracked and (plan.track~=nil or (type(plan.request)=='table' and plan.request.track~=nil)) then
        return nil,fail('build_failed','track requires version 6')
    end
    if tracked and (type(plan.request)~='table' or type(plan.track)~='table' or not equal(plan.track,plan.request.track)
        or plan.bridge~=nil or plan.dock~=nil or plan.request.bridge~=nil or plan.request.terminal_dock~=nil
        or not dense_array(plan.track.path,tracks.MAX_PATH) or type(plan.track.far)~='table'
        or not dense_array(plan.track.far.centerline,9) or not dense_array(plan.track.far.headings,8)
        or #plan.track.far.centerline~=#plan.track.far.headings+1 or #plan.track.far.headings<2) then
        return nil,fail('build_failed','invalid track plan')
    end
    local seamed=plan.version==3 or tracked
    local terminal=plan.version==4
    local direct=terminal and type(plan.dock)=='table' and type(plan.dock.geometry)=='table' and plan.dock.geometry.version==2
    local dock_evidence,dock_exact
    if terminal then
        local g=type(plan.dock)=='table' and plan.dock.geometry
        if not dock_geometry or type(dock_geometry.evidence)~='function' or type(ops)~='table'
            or type(ops.classify)~='function' or type(plan.request)~='table'
            or not equal(g,plan.request.terminal_dock) then
            return nil,fail('build_failed','invalid terminal dock dependencies or geometry')
        end
        local why
        dock_evidence,why=dock_geometry.evidence(g,plan.survey_bounds,ops.classify)
        if not dock_evidence then return nil,fail('build_failed','invalid dock evidence: '..tostring(why)) end
        dock_exact={}
        for _,p in ipairs(dock_evidence.expectations) do dock_exact[p.x..':'..p.y..':'..p.z]=true end
    elseif plan.dock~=nil or (plan.request and plan.request.terminal_dock~=nil) then
        return nil,fail('build_failed','terminal dock requires version 4')
    end
    -- Version 5 is a bridge: a growing, non-terminal road plan with deck writes.
    local bridge=plan.version==5
    local bridge_direct=false
    local bridge_evidence
    local bridge_exact={}
    if bridge then
        local g=type(plan.bridge)=='table' and plan.bridge.geometry
        if not bridge_geometry or type(bridge_geometry.evidence)~='function'
            or type(bridge_geometry.direct_join)~='function' or type(ops)~='table'
            or type(ops.classify)~='function' or type(plan.request)~='table' or type(g)~='table'
            or not equal(g,plan.request.bridge) or plan.dock~=nil or plan.request.terminal_dock~=nil then
            return nil,fail('build_failed','invalid bridge dependencies or geometry')
        end
        local why
        bridge_evidence,why=bridge_geometry.evidence(g,plan.survey_bounds,ops.classify)
        if not bridge_evidence then return nil,fail('build_failed','invalid bridge evidence: '..tostring(why)) end
        bridge_direct=g.kind=='direct'
        for _,p in ipairs(bridge_evidence.expectations) do bridge_exact[p.x..':'..p.y..':'..p.z]=true end
    elseif plan.bridge~=nil or (plan.request and plan.request.bridge~=nil) then
        return nil,fail('build_failed','bridge requires version 5')
    end
    local approach_direct=direct or bridge_direct or tracked
    local e=plan.endpoints or {}
    local provenance=plan.request and plan.request.provenance or {}
    local has_connector=(e.start and e.start.connector) or (e.goal and e.goal.connector)
    if (plan.version~=1 and plan.version~=2 and plan.version~=3 and plan.version~=4 and plan.version~=5 and not tracked)
        or (plan.version==1 and (plan.connector_version~=nil or has_connector))
        or (plan.version==2 and (plan.connector_version~=1 or not has_connector))
        or (plan.version==3 and (plan.seam_version~=1 or (e.start and e.start.connector)
            or plan.connector_version~=((e.goal and e.goal.connector) and 1 or nil)))
        or (plan.version==4 and (plan.seam_version~=1 or has_connector or plan.connector_version~=nil))
        or ((plan.version==5 or tracked) and (plan.seam_version~=1 or has_connector or plan.connector_version~=nil))
        or (plan.version~=3 and plan.version~=4 and plan.version~=5 and not tracked and plan.seam_version~=nil)
        or plan.connector or plan.connectors or e.connector or e.connectors
        or provenance.connector or provenance.connectors
        or (e.start and e.start.connectors) or (e.goal and e.goal.connectors)
        or (provenance.start and provenance.start.connectors)
        or (provenance.goal and provenance.goal.connectors)
        or (plan.version==1 and ((provenance.start and provenance.start.connector)
            or (provenance.goal and provenance.goal.connector))) then
        return nil,fail('build_failed','unsupported plan version or connector')
    end
    if plan.version==2 then
        -- Connector transition columns stay full blocks (compose locks them);
        -- reject a shaped write there even if a plan was edited by hand.
        local transition={}
        for _,side in ipairs({'start','goal'}) do
            local c=e[side] and e[side].connector
            if type(c)=='table' and type(c.transition)=='table' and type(c.transition.surfaces)=='table' then
                for _,p in ipairs(c.transition.surfaces) do
                    if valid_position(p) then transition[p.x..':'..p.z]=true end
                end
            end
        end
        for _,p in ipairs(plan.writes) do
            if valid_position(p) and transition[p.x..':'..p.z] and (p.name~=nil or p.param2~=nil) then
                return nil,fail('build_failed','shaped road write in a connector transition column')
            end
        end
    end
    if plan.version==3 or terminal or bridge or tracked then
        local request=plan.request
        local patch=request and request.start_seam
        local ok=seam and raster and seam.validate(raster,patch)
        if not ok or type(ops)~='table' or type(ops.classify)~='function'
            or type(request.provenance)~='table' or type(e.start)~='table'
            or type(e.goal)~='table' or not valid_position(request.start) or not valid_position(request.goal)
            or not equal(e.start.resolved,request.start) or not equal(e.goal.resolved,request.goal)
            or e.start.origin~='growth_seam' or not equal(e,request.provenance)
            or request.start_heading~=patch.heading or not equal(request.start,patch.endpoint)
            or type(plan.parameters)~='table' or not materials.is_road_full(plan.parameters.road_material)
            or not dense_array(plan.centerline,1024) or #plan.centerline<(approach_direct and 1 or 2)
            or (approach_direct and #plan.centerline~=1)
            or not dense_array(plan.headings,1023) or #plan.headings~=#plan.centerline-1
            or not dense_array(plan.expectations,50000) or not dense_array(plan.writes,10000)
            or not equal(plan.centerline[1],request.start) or not equal(plan.centerline[#plan.centerline],request.goal) then
            return nil,fail('build_failed','invalid growth seam provenance or route')
        end
        local exact,written,observed={},{},{}
        local function key(p) return p.x..':'..p.y..':'..p.z end
        for _,p in ipairs(plan.expectations) do
            if not valid_position(p) or observed[key(p)] then return nil,fail('build_failed','invalid growth expectations') end
            observed[key(p)]=p
            if p.name~=nil then exact[key(p)]=p end
        end
        for _,p in ipairs(plan.writes) do
            if not valid_position(p) or written[key(p)] or not observed[key(p)]
                or (p.kind~='road' and p.kind~='air' and p.kind~='fill' and not (terminal and p.kind=='dock')
                    and not ((bridge or tracked) and p.kind=='deck'))
                or (p.kind=='fill' and (type(p.material)~='string' or p.material=='')) then
                return nil,fail('build_failed','invalid or uninspected growth write')
            end
            written[key(p)]=p
        end
        local deck={}
        if terminal then
            local g=plan.dock.geometry
            if not equal(request.goal,g.landing) or request.goal_attachment~=nil
                or (not direct and plan.headings[#plan.headings]~=g.arrival_heading)
                or (direct and (type(dock_geometry.direct_join)~='function'
                    or not dock_geometry.direct_join(g,patch))) then
                return nil,fail('build_failed','invalid dock approach heading or landing')
            end
            for _,p in ipairs(dock_evidence.expectations) do
                local q=exact[key(p)]
                if not q or not equal(q,p) then return nil,fail('build_failed','missing exact dock evidence') end
                exact[key(p)]=nil
            end
            for _,p in ipairs(dock_evidence.deck) do
                local k=key(p); deck[k]=true
                local w=written[k]
                if not w or w.kind~='dock' or w.material~='mcl_core:wood' or w.name~=nil or w.param2~=nil then
                    return nil,fail('build_failed','missing or invalid dock deck write')
                end
            end
        end
        local bridge_columns,bridge_caps,bridge_clears={},{},{}
        local bridge_g,bridge_far
        if bridge then
            bridge_g=plan.bridge.geometry
            local a=request.goal_attachment
            local attached=type(a)=='table' and a.kind=='bridge' and a.version==1
                and type(a.headings)=='table' and #a.headings==1 and a.headings[1]==bridge_g.heading
            if not equal(request.goal,bridge_g.landing)
                or (bridge_direct and (request.goal_attachment~=nil or not bridge_geometry.direct_join(bridge_g,patch)))
                or (not bridge_direct and (not attached or plan.headings[#plan.headings]~=bridge_g.heading)) then
                return nil,fail('build_failed','invalid bridge approach heading or landing')
            end
            for _,p in ipairs(bridge_evidence.expectations) do
                local q=exact[key(p)]
                if not q or not equal(q,p) then return nil,fail('build_failed','missing exact bridge evidence') end
                exact[key(p)]=nil
            end
            for _,p in ipairs(bridge_evidence.deck) do
                local k=key(p); deck[k]=true; bridge_columns[p.x..':'..p.z]=true
                local w=written[k]
                if not w or w.kind~='deck' or w.material~=bridge_g.material or w.name~=nil or w.param2~=nil then
                    return nil,fail('build_failed','missing or invalid bridge deck write')
                end
            end
            -- The far edge is the one lattice edge [P, P+4], recorded beside the approach.
            for _,p in ipairs(bridge_evidence.clears) do
                local w=written[key(p)]
                if not w or w.kind~='air' then return nil,fail('build_failed','missing bridge plant clear write') end
                bridge_clears[key(p)]=true
            end
            bridge_far=plan.bridge.far
            local P,P4=bridge_evidence.far[1],bridge_evidence.far[2]
            if type(bridge_far)~='table' or not dense_array(bridge_far.centerline,2) or #bridge_far.centerline~=2
                or not dense_array(bridge_far.headings,1) or #bridge_far.headings~=1
                or bridge_far.headings[1]~=bridge_g.heading or not equal(bridge_far.centerline[1],P)
                or not valid_position(bridge_far.centerline[2]) or bridge_far.centerline[2].x~=P4.x
                or bridge_far.centerline[2].z~=P4.z then
                return nil,fail('build_failed','invalid bridge far edge')
            end
        end
        for _,p in ipairs(patch.preserved) do
            local q=exact[key(p)]
            -- Preserved nodes are never written, except that recorded clearance (air)
            -- may take a planned air write that removes settled thin snow.
            local w=written[key(p)]
            if not q or not equal(p,q) or (w and not (p.name=='air' and w.kind=='air')) then
                return nil,fail('build_failed','incomplete or written seam preservation')
            end
            exact[key(p)]=nil
        end
        -- An optional arrival at a published exit: its exact preserved nodes
        -- must be expected and never written, and the last heading must face in.
        local arrival_ok,_,arrival_headings=seam.check_goal_attachment(request)
        if not arrival_ok then return nil,fail('build_failed','invalid goal attachment') end
        local goal_connector=e.goal.connector
        local transition_surfaces={}
        local transition_columns={}
        if goal_connector then
            local c=goal_connector
            if c.version~=1 or c.origin~='published_exit' or not dense_array(c.preserved,50000) or #c.preserved==0
                or type(c.transition)~='table' or not dense_array(c.transition.surfaces,50000)
                or not valid_position(c.landing) or not arrival_headings
                or not arrival_headings[plan.headings[#plan.headings]]
                or not equal(plan.centerline[#plan.centerline],c.landing) then
                return nil,fail('build_failed','invalid arrival connector')
            end
            for _,p in ipairs(c.preserved) do
                local q=exact[key(p)]
                if not valid_position(p) or not q or written[key(p)] or q.name~=p.name or q.param2~=p.param2
                    or q.has_metadata~=false or p.has_metadata~=false or q.protected~=false or p.protected~=false then
                    return nil,fail('build_failed','arrival connector preservation is incomplete')
                end
                exact[key(p)]=nil
            end
            for _,p in ipairs(c.transition.surfaces) do
                if not valid_position(p) or p.y~=c.landing.y then
                    return nil,fail('build_failed','invalid arrival transition surface')
                end
                transition_surfaces[#transition_surfaces+1]=p
                transition_columns[p.x..':'..p.z]=true
            end
        end
        if next(exact) then return nil,fail('build_failed','unattributed exact expectation') end
        local dirs={{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
        local heading=patch.heading
        local route_surfaces={}
        local prior={columns=patch.surfaces}
        for i,h in ipairs(plan.headings) do
            local a,b=plan.centerline[i],plan.centerline[i+1]
            if not valid_position(a) or not valid_position(b) or type(h)~='number' or h~=math.floor(h) or h<0 or h>7
                or b.x-a.x~=4*dirs[h+1][1] or b.z-a.z~=4*dirs[h+1][2]
                or math.min(math.abs(h-heading),8-math.abs(h-heading))>1 then
                return nil,fail('build_failed','invalid growth route heading')
            end
            local edge
            if terminal and i==#plan.headings then edge=raster.terminal_segment(a,b)
            else edge=raster.segment(a,b) end
            if not edge or edge.grade>0.25 or not raster.join(prior,edge)
                or not raster.join({columns=patch.surfaces},edge) then
                return nil,fail('build_failed','invalid growth route geometry')
            end
            for _,p in ipairs(edge.columns) do
                local k=p.x..':'..p.z
                if route_surfaces[k] and route_surfaces[k].y~=p.y then
                    return nil,fail('build_failed','conflicting growth surface heights')
                end
                route_surfaces[k]=p
            end
            prior=edge; heading=h
        end
        for _,p in ipairs(transition_surfaces) do
            local k=p.x..':'..p.z
            if route_surfaces[k] and route_surfaces[k].y~=p.y then
                return nil,fail('build_failed','arrival transition conflicts with the road')
            end
            route_surfaces[k]=route_surfaces[k] or {x=p.x,y=p.y,z=p.z}
        end
        if bridge then
            local dir,far_row=bridge_g.direction,bridge_g.length+2
            local function at(row,side)
                return (bridge_g.landing.x+dir.x*row-dir.z*side)..':'..(bridge_g.landing.z+dir.z*row+dir.x*side)
            end
            local edge=raster.segment(bridge_far.centerline[1],bridge_far.centerline[2])
            if not edge or edge.grade>0.25 then return nil,fail('build_failed','invalid bridge far edge geometry') end
            for _,p in ipairs(edge.columns) do
                local k=p.x..':'..p.z
                if route_surfaces[k] then return nil,fail('build_failed','bridge far edge overlaps approach') end
                route_surfaces[k]=p
            end
            local roads={}
            for k,q in pairs(route_surfaces) do roads[k]=q end
            for _,p in ipairs(patch.surfaces) do roads[p.x..':'..p.z]=roads[p.x..':'..p.z] or p end
            for side=-1,1 do
                for _,row in ipairs({1,far_row}) do
                    local k=at(row,side)
                    bridge_caps[k]=true
                    if not roads[k] or roads[k].y~=bridge_g.deck_y then
                        return nil,fail('build_failed','bridge cap is missing or not at deck height')
                    end
                end
            end
            for _,p in ipairs(bridge_evidence.deck) do
                if roads[p.x..':'..p.z] then return nil,fail('build_failed','bridge deck overlaps road') end
            end
            for _,p in ipairs(bridge_evidence.deck) do
                for _,d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                    local k=(p.x+d[1])..':'..(p.z+d[2])
                    if roads[k] and not bridge_caps[k] then
                        return nil,fail('build_failed','bridge deck touches road beyond its caps')
                    end
                end
            end
        end
        if terminal then
            local landing={}
            for i=1,3 do local p=dock_evidence.deck[i]; landing[p.x..':'..p.z]=true end
            for i,p in ipairs(dock_evidence.deck) do
                local q=route_surfaces[p.x..':'..p.z]
                if (direct and q) or (not direct and ((i<=3 and (not q or q.y~=p.y)) or (i>3 and q))) then
                    return nil,fail('build_failed','invalid dock and approach join')
                end
                if not direct and i>3 then
                    for _,d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                        local k=(p.x+d[1])..':'..(p.z+d[2])
                        if route_surfaces[k] and not landing[k] then
                            return nil,fail('build_failed','approach touches dock beyond landing')
                        end
                    end
                end
            end
        end
        local function state(p,y)
            local id=p.x..':'..y..':'..p.z
            local entry=observed[id]
            if entry and entry.name then
                entry=ops.classify({name=entry.name,param2=entry.param2},entry.has_metadata)
            end
            return entry,written[id]
        end
        if tracked then
            -- The far road starts fresh where the track ends: ordinary edges, no seam.
            local far=plan.track.far
            local prior,previous_heading
            for i,h in ipairs(far.headings) do
                local a,b=far.centerline[i],far.centerline[i+1]
                if not valid_position(a) or not valid_position(b) or type(h)~='number' or h~=math.floor(h) or h<0 or h>7
                    or b.x-a.x~=4*dirs[h+1][1] or b.z-a.z~=4*dirs[h+1][2]
                    or (previous_heading and math.min(math.abs(h-previous_heading),8-math.abs(h-previous_heading))>1) then
                    return nil,fail('build_failed','invalid track far road heading')
                end
                local edge=raster.segment(a,b)
                if not edge or edge.grade>0.25 or (prior and not raster.join(prior,edge)) then
                    return nil,fail('build_failed','invalid track far road geometry')
                end
                for _,p in ipairs(edge.columns) do
                    local k=p.x..':'..p.z
                    if route_surfaces[k] and route_surfaces[k].y~=p.y then
                        return nil,fail('build_failed','conflicting track far road heights')
                    end
                    route_surfaces[k]=p
                end
                prior,previous_heading=edge,h
            end
        end
        if not build.validate_surface_steps(route_surfaces) then
            return nil,fail('build_failed','adjacent growth surfaces exceed one node')
        end
        local track_cells,track_decks={},{}
        if tracked then
            -- The track itself: connected, level with the roads either side, shapes as its path dictates.
            local far_map={}
            for k,q in pairs(route_surfaces) do far_map[k]=q.y end
            local seam_map=tracks.column_map(patch.surfaces)
            for k in pairs(far_map) do
                if seam_map[k]~=nil then return nil,fail('build_failed','track far road overlaps the seam') end
            end
            if not tracks.check(plan.track.path,seam_map,far_map) then
                return nil,fail('build_failed','invalid track path')
            end
            for i,q in ipairs(tracks.layout(plan.track.path)) do
                if not valid_position(q) then return nil,fail('build_failed','invalid track cell') end
                local k=q.x..':'..q.z
                route_surfaces[k]={x=q.x,y=q.y,z=q.z}
                track_cells[k]={kind=materials.kind_of(q.name),param2=q.param2}
                if q.deck then track_decks[k]=true end
            end
        end
        local preserved_nodes={}
        for _,q in ipairs(patch.preserved) do preserved_nodes[key(q)]=q end
        for _,p in pairs(route_surfaces) do
            local road,write=state(p,p.y)
            -- An exact preserved seam node may be an allowlisted shaped road; it is never written.
            local q=preserved_nodes[key(p)]
            local shaped_seam=q~=nil and write_shape_ok({kind='road',name=q.name,param2=q.param2})
            local planks=track_decks[p.x..':'..p.z]
            if planks then
                -- A footbridge plank replaces air or water; nothing is supported or filled beneath it.
                if not write or write.kind~='deck' or not state(p,p.y-1) then
                    return nil,fail('build_failed','missing footbridge plank expectation or write')
                end
            elseif not road or not ((road.kind=='natural' and materials.is_road_full(road.material) and not write)
                or (write and (write.kind=='road' or terminal and deck[key(p)] and write.kind=='dock')) or shaped_seam) then
                return nil,fail('build_failed','missing road expectation or required write')
            end
            for y=p.y+1,p.y+3 do
                local entry,w=state(p,y)
                -- A recorded-air seam node may be cleared of thin snow settled since.
                local snow_clear=w and w.kind=='air' and entry and entry.kind=='air'
                    and preserved_nodes[p.x..':'..y..':'..p.z]~=nil
                if not entry or not ((entry.kind=='air' and not w) or (entry.kind~='air' and w and w.kind=='air') or snow_clear) then
                    return nil,fail('build_failed','missing clearance expectation or required write')
                end
            end
            local bottom=state(p,p.y+3)
            if bottom and bottom.kind=='replaceable' and TALL_TOP[bottom.material] then
                local top,top_write=state(p,p.y+4)
                if not top or top.kind~='replaceable' or top.material~=TALL_TOP[bottom.material]
                    or not top_write or top_write.kind~='air' then
                    return nil,fail('build_failed','missing double plant top clearance')
                end
            end
            local supported=planks==true
            local fills={}
            for y=p.y-1,p.y-2,-1 do
                if supported then break end
                local entry,w=state(p,y)
                if not entry then return nil,fail('build_failed','missing support expectation') end
                if entry.kind=='natural' and not w then
                    for _,fill in ipairs(fills) do
                        local expected_fill=entry.material=='mcl_core:grass_path'
                            and 'mcl_core:dirt' or entry.material
                        if fill.material~=expected_fill then
                            return nil,fail('build_failed','fill differs from natural support material')
                        end
                    end
                    supported=true; break
                end
                if not w or w.kind~='fill' or (entry.kind~='air' and entry.kind~='replaceable') then
                    return nil,fail('build_failed','missing required fill')
                end
                fills[#fills+1]=w
            end
            if not supported then return nil,fail('build_failed','missing natural fill support') end
        end
        if bridge then
            for _,p in ipairs(bridge_evidence.deck) do
                for y=p.y+1,p.y+3 do
                    local entry,w=state(p,y)
                    if not entry or not ((entry.kind=='air' and not w)
                        or (entry.kind=='replaceable' and w and w.kind=='air')) then
                        return nil,fail('build_failed','missing bridge headroom expectation or required write')
                    end
                end
            end
        end
        for _,p in ipairs(plan.writes) do
            local surface=route_surfaces[p.x..':'..p.z]
            local entry=observed[key(p)]
            if entry and entry.name then entry=ops.classify({name=entry.name,param2=entry.param2},entry.has_metadata) end
            local bottom=surface and state(p,surface.y+3)
            local fern_top=surface and p.y==surface.y+4 and bottom
                and bottom.kind=='replaceable' and TALL_TOP[bottom.material]
                and entry.kind=='replaceable' and entry.material==TALL_TOP[bottom.material]
            local cell=track_cells[p.x..':'..p.z]
            local plank=track_decks[p.x..':'..p.z] and p.kind=='deck' and p.y==surface.y
                and p.material==tracks.DECK_MATERIAL and p.name==nil and p.param2==nil
            if cell and p.kind=='road' and p.y==surface.y
                and (track_decks[p.x..':'..p.z] or materials.kind_of(p.name or materials.default.full)~=cell.kind or (p.param2 or 0)~=cell.param2) then
                return nil,fail('build_failed','track shape differs from its path')
            end
            local deck_write=((terminal and p.kind=='dock' or bridge and p.kind=='deck') and deck[key(p)]) or plank
            local deck_clear=bridge and p.kind=='air' and bridge_columns[p.x..':'..p.z]
                and p.y>bridge_g.deck_y and p.y<=bridge_g.deck_y+3 and entry.kind=='replaceable'
            deck_clear=deck_clear or (bridge and p.kind=='air' and bridge_clears[key(p)] and entry.kind=='replaceable')
            if bridge and p.kind=='road' and bridge_caps[p.x..':'..p.z]
                and (p.name~=nil and not materials.is_road_full(p.name) or (p.param2 or 0)~=0) then
                return nil,fail('build_failed','bridge cap must be a full road block')
            end
            if (not surface and not deck_write and not deck_clear) or (surface and p.y<surface.y-1) or (surface and p.y>surface.y+3 and not fern_top)
                or (surface and p.y==surface.y and p.kind~='road' and not deck_write)
                or (surface and p.y<surface.y and p.kind~='fill')
                or (surface and p.y>surface.y and p.kind~='air')
                or ((p.kind=='dock' or p.kind=='deck') and not deck_write)
                or (transition_columns[p.x..':'..p.z] and (p.name~=nil or p.param2~=nil))
                or observed[key(p)].protected~=false
                or (not deck_write and entry.kind~='natural' and entry.kind~='air' and entry.kind~='replaceable') then
                return nil,fail('build_failed','write outside growth geometry')
            end
        end
        -- A preserved overlap is already constructed only if it has a road,
        -- solid support and clear headroom. This rejects a removed required
        -- road, fill, cut or clearance operation independently of composition.
        local nodes={}
        for _,p in ipairs(patch.preserved) do nodes[key(p)]=p end
        for _,p in ipairs(patch.surfaces) do
            local function at(y) return nodes[p.x..':'..y..':'..p.z] end
            local road,support=at(p.y),at(p.y-1)
            local classified=support and ops.classify({name=support.name,param2=support.param2},false)
            if not road or (not materials.is_road_full(road.name) and not write_shape_ok({kind='road',name=road.name,param2=road.param2}))
                or not classified or classified.kind~='natural' then
                return nil,fail('build_failed','seam road or support requires construction')
            end
            for y=p.y+1,p.y+3 do
                if not at(y) or at(y).name~='air' then return nil,fail('build_failed','seam headroom requires construction') end
            end
        end
    end
    if plan.version==2 then
        local exact, written = {}, {}
        local function key(p) return p.x..':'..p.y..':'..p.z end
        local observed={}
        for _,p in ipairs(plan.expectations) do
            if not valid_position(p) or observed[key(p)] then
                return nil,fail('build_failed','invalid or duplicate construction expectation')
            end
            observed[key(p)]=true
            if p.name then
                if type(p.name)~='string' or p.name=='' or type(p.param2)~='number'
                    or p.param2~=math.floor(p.param2) or p.param2<0 or p.param2>255
                    or p.has_metadata~=false or p.protected~=false then
                    return nil,fail('build_failed','invalid exact connector expectation')
                end
                exact[key(p)]=p
            end
        end
        for _,p in ipairs(plan.writes) do
            if not valid_position(p) or written[key(p)] then
                return nil,fail('build_failed','invalid or duplicate construction write')
            end
            written[key(p)]=true
        end
        for _,side in ipairs({'start','goal'}) do
            local connector=e[side] and e[side].connector
            local other=provenance[side] and provenance[side].connector
            if (connector~=nil) ~= (other~=nil) then
                return nil,fail('build_failed','inconsistent connector provenance')
            end
            if connector then
                if connector.version~=1 or other.version~=1 or not equal(connector,other)
                    or type(connector.preserved)~='table'
                    or #connector.preserved==0 then
                    return nil,fail('build_failed','invalid connector expectations')
                end
                for _,p in ipairs(connector.preserved) do
                    if not valid_position(p) then return nil,fail('build_failed','invalid preserved position') end
                    local q=exact[key(p)]
                    if not q or written[key(p)] or q.name~=p.name or q.param2~=p.param2
                        or q.has_metadata~=false or p.has_metadata~=false
                        or q.protected~=false or p.protected~=false then
                        return nil,fail('build_failed','connector preservation is incomplete')
                    end
                end
            end
        end
    end
    local blocks,seen={},{}
    for _,p in ipairs(plan.expectations) do
        local x,y,z=math.floor(p.x/16)*16,math.floor(p.y/16)*16,math.floor(p.z/16)*16
        local key=x..':'..y..':'..z
        if not seen[key] then
            seen[key]=true; blocks[#blocks+1]={x=x,y=y,z=z}
        end
    end
    -- A mile marker's mapblock is loaded with the road's, but never gates the build.
    local m=plan.marker
    if type(m)=='table' and valid_position(m) then
        local x,y,z=math.floor(m.x/16)*16,math.floor(m.y/16)*16,math.floor(m.z/16)*16
        if not seen[x..':'..y..':'..z] then blocks[#blocks+1]={x=x,y=y,z=z} end
    end
    local self={cancelled=false,index=1}
    function self:cancel() self.cancelled=true end
    local function finish(err,metrics) if not self.cancelled then done(err,metrics) end end
    local tick
    local function final()
        local started=ops.now()
        -- Optional coordination hook (for example the Towns writer check). It
        -- runs in the same synchronous callback as the writes. 'defer' reloads
        -- the blocks later; a failure performs zero writes.
        if ops.guard then
            local verdict,why=ops.guard(plan)
            if verdict=='defer' then
                self.index=1
                local ok,err=pcall(ops.after,1,function() if not self.cancelled then tick() end end)
                if not ok then finish(fail('build_failed','cannot schedule construction: '..tostring(err))) end
                return
            elseif verdict~='ok' then
                return finish(type(why)=='table' and why or fail('build_failed','construction guard rejected the plan'))
            end
        end
        if terminal or bridge then
            if type(ops.access.get_natural_light)~='function' then
                return finish(fail('build_failed','dock daylight check unavailable'))
            end
            for _,p in ipairs((dock_evidence or bridge_evidence).light_checks) do
                if ops.access.get_natural_light(p,0.5)~=15 then
                    return finish(fail('stale_plan','dock daylight changed or is unknown'))
                end
            end
        end
        -- Snow can melt while a long search runs. A planned clear already
        -- removes the snow, so its disappearance has the same outcome.
        local clears={}
        for _,p in ipairs(plan.writes) do
            if p.kind=='air' then clears[p.x..':'..p.y..':'..p.z]=true end
        end
        local seam_index=(seamed or terminal or bridge) and seam.preserved_index(plan.request.start_seam.preserved) or nil
        for _,p in ipairs(plan.expectations) do
            local node=ops.access.get_node(p)
            local meta=node and ops.access.has_metadata(p)
            local entry=ops.classify(node,meta)
            local timer=ops.has_timer(p)
            if timer or ((terminal or bridge) and timer~=false) or (seamed and p.name~=nil and timer~=false) then
                return finish(fail(seamed and p.name~=nil and 'seam_changed' or 'stale_plan',
                    'a node timer is active or unknown in the construction footprint'))
            end
            local protected=ops.access.is_protected(p,plan.owner)
            if p.name ~= nil then
                local is_dock=(terminal and dock_exact or bridge and bridge_exact or {})[p.x..':'..p.y..':'..p.z]
                local same_name=node and (node.name==p.name
                    or (not is_dock and seam~=nil and seam.canonical(node.name)==seam.canonical(p.name)))
                if (plan.version~=2 and not seamed and not terminal and not bridge) or not node
                    or (not (same_name and node.param2==p.param2)
                        and not (seam_index and seam_index[p.x..':'..p.y..':'..p.z]
                            and seam.matches_node(p,node,seam_index))) or meta~=p.has_metadata
                    or protected~=p.protected then
                    return finish(fail(seamed and 'seam_changed' or 'stale_plan','preserved node changed at '..p.x..','..p.y..','..p.z))
                end
            else
            -- A replaceable plant or snow layer that vanished after the survey (melted,
            -- popped off, eaten) is harmless where the plan clears that very node anyway.
            local melted_snow=p.kind=='replaceable'
                and entry.kind=='air' and clears[p.x..':'..p.y..':'..p.z]
            local grass_changed=p.kind=='natural' and entry.kind=='natural'
                and p.material=='mcl_core:dirt_with_grass_snow' and entry.material=='mcl_core:dirt_with_grass'
            local grass_decayed=p.kind=='natural' and entry.kind=='natural'
                and p.material=='mcl_core:dirt_with_grass' and entry.material=='mcl_core:dirt'
            if (not melted_snow and not grass_changed and not grass_decayed
                and (entry.kind~=p.kind or entry.material~=p.material
                    or (p.node_param2~=nil and entry.node_param2~=p.node_param2))) or protected~=p.protected then
                local err=fail('stale_plan',stale_detail(p,node,entry,meta,protected))
                -- Surveyed terrain that differs while protection and metadata are
                -- unchanged is drift the caller may re-survey; nothing was written.
                if node and not meta and not timer and protected==p.protected then err.cause='terrain_changed' end
                return finish(err)
            end
            end
        end
        local count=0
        for _,p in ipairs(plan.writes) do
            local node=p.kind=='road' and {name=p.name or 'mcl_core:cobble',param2=p.param2 or 0}
                or {name=p.kind=='air' and 'air' or p.material}
            local ok,err=pcall(ops.write,p,node)
            if not ok then
                return finish(fail('partial_build','construction stopped after '..count..' completed writes; the failed write may also have changed terrain: '..tostring(err)),
                    {writes=count,pause_seconds=ops.now()-started})
            end
            count=count+1
        end
        pcall(build.place_marker,plan,ops)
        pcall(build.clear_trunks,plan,ops)
        finish(nil,{writes=count,pause_seconds=ops.now()-started})
    end
    tick=function()
        if self.cancelled then return end
        local stop=math.min(self.index+15,#blocks)
        for i=self.index,stop do
            local p=blocks[i]
            local ok,result=pcall(ops.load,p,{x=p.x+15,y=p.y+15,z=p.z+15})
            if not ok or result==false then return finish(fail('build_failed','could not load construction terrain')) end
        end
        self.index=stop+1
        if self.index<=#blocks then
            local ok,err=pcall(ops.after,0,tick)
            if not ok then finish(fail('build_failed','cannot schedule construction: '..tostring(err))) end
        else
            local ok,err=pcall(final)
            if not ok then finish(fail('build_failed','construction preflight failed: '..tostring(err))) end
        end
    end
    local ok,err=pcall(ops.after,0,tick)
    if not ok then return nil,fail('build_failed','cannot schedule construction: '..tostring(err)) end
    return self
end
return build
