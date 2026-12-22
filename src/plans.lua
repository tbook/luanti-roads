-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure composition of a route against the same immutable terrain snapshot.
local plans = {}
local raster, edges, seam, shapes
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
local tracks=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/track.lua')
-- Two-node plants cleared as a pair. Keys are canonical materials (surface.lua).
local TALL_TOP = {['mcl_flowers:double_fern']='mcl_flowers:double_fern_top',
    ['mcl_flowers:double_grass']='mcl_flowers:double_grass_top'}
local dirs ={{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
local function copy(v)
    if type(v) ~= 'table' then return v end
    local result = {}
    for k, value in pairs(v) do result[k] = copy(value) end
    return result
end
local function fail(code, reason, position, extra)
    local e = extra or {}; e.code, e.reason, e.position = code, reason, position
    return nil, e
end
local function finite(n) return type(n)=='number' and n==n and n~=math.huge and n~=-math.huge end
local function integer(n) return finite(n) and n==math.floor(n) end
local function point(p) return type(p)=='table' and integer(p.x) and integer(p.y) and integer(p.z) end
local function same(a,b) return point(a) and point(b) and a.x==b.x and a.y==b.y and a.z==b.z end
local function key(x,z) return x .. ':' .. z end
local function sort_nodes(a,b)
    if a.x ~= b.x then return a.x < b.x end
    if a.z ~= b.z then return a.z < b.z end
    return a.y < b.y
end
function plans.set_dependencies(r, e)
    if type(r) ~= 'table' or type(r.segment) ~= 'function' or type(r.join) ~= 'function'
        or type(e) ~= 'table' or type(e.evaluate) ~= 'function' then
        return nil, 'raster and edge dependencies are required'
    end
    raster, edges = r, e
    return true
end
function plans.set_seam_dependency(s) seam=s end
function plans.set_shapes_dependency(s) shapes=s end

-- Mile marker spot: beside the lattice point nearest the middle of the leg, on
-- the right of the direction of travel, at least one node clear of every road
-- surface. Returns nil (no marker) whenever the surveyed spot is unsuitable.
function plans.marker(terrain, route, surfaces, seam_surfaces, node_name)
    local n = #route.headings
    if n < 4 then return nil end
    local mid = math.floor((#route.centerline + 1) / 2)
    local c, d = route.centerline[mid], dirs[route.headings[math.min(mid, n)] + 1]
    local rx, rz = d[2], -d[1]
    local seam_map = {}
    for _, p in ipairs(seam_surfaces or {}) do seam_map[key(p.x, p.z)] = true end
    local function road(x, z) return surfaces[key(x, z)] ~= nil or seam_map[key(x, z)] end
    for k = 2, 5 do
        local x, z = c.x + k * rx, c.z + k * rz
        local clear = true
        for ox = -1, 1 do
            for oz = -1, 1 do if road(x + ox, z + oz) then clear = false end end
        end
        if clear then
            local col = terrain.get_column(x, z)
            if type(col) ~= 'table' or col.status ~= 'ok' or type(col.band) ~= 'table'
                or not integer(col.ground_y) or math.abs(col.ground_y - c.y) > 1 then return nil end
            local ground, here = col.band[0], col.band[1]
            if type(ground) ~= 'table' or ground.kind ~= 'natural' or ground.protected ~= false
                or materials.is_road_full(ground.material) or type(here) ~= 'table' or here.protected ~= false
                or not (here.kind == 'air' or here.kind == 'replaceable' and not TALL_TOP[here.material]
                    and here.node_param2 == nil) then return nil end
            return {x = x, y = col.ground_y + 1, z = z, name = node_name,
                ground = {kind = 'natural', material = ground.material},
                here = {kind = here.kind, material = here.material}}
        end
    end
    return nil
end

function plans.compose(terrain, route, config)
    if not raster or not edges or type(terrain) ~= 'table' or type(terrain.get_column) ~= 'function'
        or type(config) ~= 'table' or config.road_material == nil then
        return fail('invalid_config', 'dependencies, terrain, and road_material are required')
    end
    local cap = config.max_writes
    if cap == nil then cap = 10000 end
    if not integer(cap) or cap < 1 or cap > 10000 then
        return fail('invalid_config', 'max_writes must be an integer between 1 and 10000')
    end
    if type(route) ~= 'table' or type(route.centerline) ~= 'table' or #route.centerline < (((route.request and route.request.terminal_dock and route.request.terminal_dock.version==2)
            or (route.request and type(route.request.bridge)=='table' and route.request.bridge.kind=='direct')
            or (route.request and route.request.track~=nil)) and 1 or 2)
        or type(route.headings) ~= 'table' or #route.headings ~= #route.centerline - 1
        or type(route.request) ~= 'table' or type(route.request.provenance) ~= 'table'
        or type(route.parameters) ~= 'table' or type(route.metrics) ~= 'table' or not finite(route.cost) then
        return fail('composition_failed', 'route is incomplete')
    end
    if route.parameters.road_material ~= nil and route.parameters.road_material ~= config.road_material then
        return fail('invalid_config', 'road material differs from the material used by the planner')
    end
    local request = route.request
    local terminal=request.terminal_dock
    local bridge=request.bridge
    local bridge_direct=bridge~=nil and type(bridge)=='table' and bridge.kind=='direct'
    -- A track (#177) is a direct approach too: the centerline is the seam endpoint alone.
    local track=request.track
    local direct=(terminal and terminal.version==2) or bridge_direct or track~=nil
    if bridge~=nil and terminal~=nil then
        return fail('invalid_config','a request cannot carry both a terminal dock and a bridge')
    end
    if track~=nil and (bridge~=nil or terminal~=nil or type(track)~='table' or type(track.path)~='table'
        or type(track.far)~='table' or type(track.far.centerline)~='table' or type(track.far.headings)~='table'
        or #track.far.headings<2 or #track.far.headings>8 or #track.far.centerline~=#track.far.headings+1
        or config.road_material~=materials.default.full) then
        return fail('composition_failed','invalid track request')
    end
    local dock_evidence
    if terminal~=nil then
        if type(config.dock_geometry)~='table' or type(config.dock_geometry.evidence)~='function'
            or type(config.dock_classify)~='function' then
            return fail('invalid_config','terminal dock evidence dependencies are required')
        end
        local why
        dock_evidence,why=config.dock_geometry.evidence(terminal,terrain.bounds,config.dock_classify)
        if not dock_evidence then return fail('composition_failed','invalid dock evidence: '..tostring(why)) end
    end
    local bridge_evidence
    if bridge~=nil then
        local g=config.bridge_geometry
        if terminal~=nil or type(g)~='table' or type(g.evidence)~='function' or type(g.direct_join)~='function'
            or type(config.bridge_classify)~='function' then
            return fail('invalid_config','bridge evidence dependencies are required')
        end
        if type(bridge)~='table' then return fail('composition_failed','invalid bridge geometry') end
        local why
        bridge_evidence,why=g.evidence(bridge,terrain.bounds,config.bridge_classify)
        if not bridge_evidence then return fail('composition_failed','invalid bridge evidence: '..tostring(why)) end
    end
    for _,name in ipairs({'start','goal'}) do
        local p = request.provenance[name]
        if type(p) ~= 'table' or type(p.requested) ~= 'table'
            or not finite(p.requested.x) or not finite(p.requested.y) or not finite(p.requested.z) or not point(p.ground)
            or not same(p.resolved, request[name]) then
            return fail('invalid_endpoint', 'endpoint provenance is missing or inconsistent')
        end
    end
    local a,b = request.start,request.goal
    local pa,pb = request.provenance.start,request.provenance.goal
    local growth=request.start_seam~=nil
    if terminal and (not growth or pb.connector or request.goal_attachment~=nil
        or not same(terminal.landing,b) or (not direct and route.headings[#route.headings]~=terminal.arrival_heading)
        or (direct and (#route.centerline~=1 or #route.headings~=0))) then
        return fail('composition_failed','invalid terminal approach')
    end
    if bridge then
        local a=request.goal_attachment
        local attached=type(a)=='table' and a.kind=='bridge' and a.version==1
            and type(a.headings)=='table' and #a.headings==1 and a.headings[1]==bridge.heading
        if not growth or pb.connector or not same(bridge.landing,b)
            or (bridge_direct and (request.goal_attachment~=nil or #route.centerline~=1 or #route.headings~=0))
            or (not bridge_direct and (not attached or route.headings[#route.headings]~=bridge.heading)) then
            return fail('composition_failed','invalid bridge approach')
        end
    end
    if track and (not growth or pb.connector or request.goal_attachment~=nil or not same(request.start,request.goal)) then
        return fail('composition_failed','invalid track approach')
    end
    local final_headings
    if growth then
        if not seam or pa.connector then return fail('invalid_endpoint','invalid growth seam dependencies') end
        local valid,err,overlay=seam.check_request(raster,request,terrain,config.seam_access,config.seam_has_timer)
        if not valid then return nil,err end
        terrain=overlay
        if terminal and direct and (type(config.dock_geometry.direct_join)~='function'
            or not config.dock_geometry.direct_join(terminal,request.start_seam)) then
            return fail('composition_failed','invalid direct dock seam join')
        end
        if bridge_direct and not config.bridge_geometry.direct_join(bridge,request.start_seam) then
            return fail('composition_failed','invalid direct bridge seam join')
        end
        valid,err,final_headings=seam.check_goal_attachment(request)
        if not valid then return nil,err end
    elseif request.start_heading~=nil or pa.origin=='growth_seam' or request.goal_attachment~=nil then
        return fail('invalid_endpoint','growth provenance requires a seam')
    end
    local constraints, has_connector
    has_connector=pa.connector or pb.connector
    if has_connector then
        if type(edges.connector_constraints)~='function' then return fail('invalid_config','connector constraints unavailable') end
        local why; constraints,why=edges.connector_constraints(request.provenance)
        if not constraints then return fail('invalid_endpoint',why) end
    end
    local function valid_endpoint(p)
        return p.ground.x == math.floor(p.requested.x+0.5)
            and p.ground.z == math.floor(p.requested.z+0.5)
            and math.abs(p.requested.y-(p.ground.y+0.5)) <= 0.5
    end
    local dx,dz = b.x-a.x,b.z-a.z
    local rdx,rdz = pb.requested.x-pa.requested.x,pb.requested.z-pa.requested.z
    if not valid_endpoint(pa) or not valid_endpoint(pb) or (not pa.connector and not growth and not same(pa.ground,a))
        or (not direct and dx==0 and dz==0) or dx%4~=0 or dz%4~=0 or dx*dx+dz*dz>192*192
        or rdx*rdx+rdz*rdz>192*192
        or (not pb.connector and (b.x~=a.x+4*math.floor((pb.requested.x-a.x)/4+0.5)
        or b.z~=a.z+4*math.floor((pb.requested.z-a.z)/4+0.5)
        or (pb.requested.x-b.x)^2+(pb.requested.z-b.z)^2>9
        or math.abs(pb.ground.y-b.y)>2)) then
        return fail('invalid_endpoint', 'endpoint provenance is inconsistent')
    end
    local checked=terminal and {a} or {a,b}
    if not pa.connector and not growth then checked[#checked+1]=pa.ground end
    if not pb.connector then checked[#checked+1]=pb.ground end
    for _,p in ipairs(checked) do
        local ok,c = pcall(terrain.get_column,p.x,p.z)
        if not ok or type(c)~='table' or c.status~='ok' or c.ground_y~=p.y then
            return fail('invalid_endpoint', 'endpoint does not match surveyed ground', copy(p))
        end
    end
    if terminal and not direct then
        local ok,c=pcall(terrain.get_column,b.x,b.z)
        if not ok or type(c)~='table' or c.status~='ok'
            or (b.y~=c.ground_y and b.y~=c.ground_y+1) then
            return fail('invalid_endpoint','terminal landing is not supported natural ground')
        end
    end
    if not same(route.centerline[1], request.start) or not same(route.centerline[#route.centerline], request.goal) then
        return fail('invalid_endpoint', 'route endpoints do not match request')
    end
    if final_headings and not direct and not final_headings[route.headings[#route.headings]] then
        return fail('composition_failed','the final heading does not satisfy the goal attachment',copy(route.centerline[#route.centerline]))
    end
    local surfaces, surface_list = {}, {}
    -- Lay the edges of one lattice route into `surfaces`. The route's own edges join the growth
    -- seam; the far road of a track (#177) starts fresh, with no seam and no incoming heading.
    local function lay(centerline,headings,first_heading,start_seam)
        local anchor = centerline[1]
        for i=1,#headings do
            local a,b,h = centerline[i],centerline[i+1],headings[i]
            if not point(a) or not point(b) or not integer(h) or h<0 or h>7 then
                return fail('composition_failed', 'invalid centerline or heading')
            end
            local d = dirs[h+1]
            if b.x-a.x~=4*d[1] or b.z-a.z~=4*d[2] then
                return fail('composition_failed', 'heading does not match centerline', b)
            end
            local state = {i=(a.x-anchor.x)/4, j=(a.z-anchor.z)/4,
                heading=headings[i-1] or first_heading}
            local edge = edges.evaluate(terrain, anchor, state, h,
                {weights=route.parameters.weights, road_material=config.road_material, constraints=constraints,
                    start_seam=start_seam,initial=i==1,
                    terminal_goal=terminal and i==#headings and {x=b.x,y=b.y,z=b.z,heading=terminal.arrival_heading} or nil})
            if not edge.ok then return fail('composition_failed', 'edge rejected: '..tostring(edge.code)..': '..tostring(edge.reason), edge.position) end
            local ca, cb = terrain.get_column(a.x,a.z), terrain.get_column(b.x,b.z)
            if ca.ground_y ~= a.y or (cb.ground_y ~= b.y and not (terminal and i==#headings
                and b.y==cb.ground_y+1)) then
                return fail('composition_failed', 'centerline height differs from terrain', a)
            end
            local segment, err
            if terminal and i==#headings then segment,err=raster.terminal_segment(a,b)
            else segment,err=raster.segment(a,b) end
            if not segment then return fail('composition_failed', err.reason, err.position) end
            for _,p in ipairs(segment.columns) do
                local id = key(p.x,p.z)
                local old = surfaces[id]
                if old and old.y ~= p.y then
                    return fail('composition_failed', 'overlapping surface heights conflict', copy(p))
                elseif not old then
                    -- Every surface requires a road node and at least four expectations.
                    -- This independent bound prevents a no-op route exhausting memory.
                    if #surface_list >= 50000 then
                        return fail('composition_budget', 'surface allocation limit reached', copy(p), {limit=50000, observed=#surface_list+1})
                    end
                    local q = copy(p); surfaces[id] = q; surface_list[#surface_list+1] = q
                end
            end
        end
        return true
    end
    local laid,lay_err=lay(route.centerline,route.headings,growth and request.start_heading or nil,
        growth and request.start_seam or nil)
    if not laid then return nil,lay_err end
    for _,endpoint in ipairs({pa,pb}) do
        if endpoint.connector then
            local ok,err=edges.check_surfaces(terrain,endpoint.connector.transition.surfaces,config.road_material)
            if not ok then return fail('composition_failed','transition rejected: '..tostring(err.reason),err.position) end
            for _,p in ipairs(endpoint.connector.transition.surfaces) do
                local id=key(p.x,p.z); local old=surfaces[id]
                if old and old.y~=p.y then return fail('composition_failed','transition surface conflicts with road',p) end
                if not old then
                    if #surface_list>=50000 then return fail('composition_budget','surface allocation limit reached',p) end
                    local q=copy(p); surfaces[id]=q; surface_list[#surface_list+1]=q
                end
            end
        end
    end
    -- Bridge: the far edge [P, P+4] is evaluated on its own with no predecessor
    -- (state.heading=nil), because the previous column lies over the gap. The
    -- deck is never part of the centerline. It may touch road surfaces only at
    -- the full-cobble caps of row 1 and row F.
    local bridge_caps,bridge_far={},nil
    if bridge then
        local dir=bridge.direction
        local function at(row,side)
            return bridge.landing.x+dir.x*row-dir.z*side, bridge.landing.z+dir.z*row+dir.x*side
        end
        local far_row=bridge.length+2
        for side=-1,1 do
            for _,row in ipairs({1,far_row}) do
                local x,z=at(row,side); bridge_caps[key(x,z)]=true
            end
        end
        local P=bridge_evidence.far[1]
        local edge=edges.evaluate(terrain,P,{i=0,j=0,heading=nil},bridge.heading,
            {weights=route.parameters.weights,road_material=config.road_material})
        if not edge.ok then
            return fail('composition_failed','far edge rejected: '..tostring(edge.code)..': '..tostring(edge.reason),edge.position)
        end
        local approach=surfaces
        local far={}
        for _,p in ipairs(edge.segment.columns) do
            local id=key(p.x,p.z)
            if approach[id] then return fail('composition_failed','far edge overlaps approach',copy(p)) end
            if #surface_list>=50000 then
                return fail('composition_budget','surface allocation limit reached',copy(p),{limit=50000,observed=#surface_list+1})
            end
            local q=copy(p); far[id]=q; surface_list[#surface_list+1]=q
        end
        for id,q in pairs(far) do surfaces[id]=q end
        -- P is the lattice point on the far bank at deck height; only P+4 may differ.
        local c4=terrain.get_column(P.x+dir.x*4,P.z+dir.z*4)
        local c0=terrain.get_column(P.x,P.z)
        if type(c0)~='table' or c0.ground_y~=bridge.deck_y or type(c4)~='table' or c4.status~='ok' then
            return fail('composition_failed','bridge far bank is not at deck height',copy(P))
        end
        bridge_far={centerline={{x=P.x,y=P.y,z=P.z},{x=P.x+dir.x*4,y=c4.ground_y,z=P.z+dir.z*4}},headings={bridge.heading}}
        local roads={}
        for id,q in pairs(surfaces) do roads[id]=q end
        for _,p in ipairs(request.start_seam.surfaces) do roads[key(p.x,p.z)]=roads[key(p.x,p.z)] or p end
        for side=-1,1 do
            for _,row in ipairs({1,far_row}) do
                local x,z=at(row,side)
                local q=roads[key(x,z)]
                if not q or q.y~=bridge.deck_y then
                    return fail('composition_failed','bridge cap is missing or not at deck height',{x=x,y=bridge.deck_y,z=z})
                end
            end
        end
        for _,p in ipairs(bridge_evidence.deck) do
            if roads[key(p.x,p.z)] then return fail('composition_failed','bridge deck overlaps road',p) end
        end
        for _,p in ipairs(bridge_evidence.deck) do
            for _,d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                local k=key(p.x+d[1],p.z+d[2])
                if roads[k] and not bridge_caps[k] then
                    return fail('composition_failed','bridge deck touches road beyond its caps',p)
                end
            end
        end
    end
    -- Track (#177): the far road starts fresh where the track ends. It takes part in the step
    -- check and the shape layout below; the track's own cells are added after both.
    local seam_map,far_map
    local deck_columns={}
    if track then
        local laid,why=lay(track.far.centerline,track.far.headings,nil,nil)
        if not laid then return nil,why end
        seam_map=tracks.column_map(request.start_seam.surfaces)
        far_map={}
        for id,q in pairs(surfaces) do
            if seam_map[id]~=nil then return fail('composition_failed','far road overlaps the seam',copy(q)) end
            far_map[id]=q.y
        end
    end
    table.sort(surface_list, sort_nodes)
    for _,p in ipairs(surface_list) do
        for _,d in ipairs({{1,0},{0,1}}) do
            local n = surfaces[key(p.x+d[1],p.z+d[2])]
            if n and math.abs(n.y-p.y)>1 then return fail('composition_failed', 'adjacent surface rise exceeds one node', copy(p)) end
        end
    end
    -- Shaped road nodes (src/road_shapes.lua). Shapes only rename road writes,
    -- so positions and kinds match the full-block composition exactly. Growth
    -- seam surfaces are fixed to their recorded shape; connector transition
    -- surfaces and surveyed cobble that needs no write stay full blocks. Any
    -- layout failure means all full.
    local shaped = {}
    local locked, fixed = {}, {}
    -- Connector transition surfaces stay cobble: the attachment's recorded nodes expect cobble.
    local plain = {}
    if terminal then
        for i=1,3 do local p=dock_evidence.deck[i]; locked[key(p.x,p.z)]=true end
    end
    for id in pairs(bridge_caps) do locked[id]=true end
    if growth then
        local exact = {}
        for _,n in ipairs(request.start_seam.preserved) do exact[n.x..':'..n.y..':'..n.z] = n end
        for _,p in ipairs(request.start_seam.surfaces) do
            locked[key(p.x,p.z)] = true
            local n = exact[p.x..':'..p.y..':'..p.z]
            if n and not materials.is_road_full(n.name) then fixed[key(p.x,p.z)] = n end
        end
    end
    local shaping = config.shapes ~= false and config.road_material == materials.default.full
        and type(shapes) == 'table' and type(shapes.layout) == 'function'
    if not shaping and next(fixed) then
        -- Full blocks beside a fixed slab or stair could leave a step above half a node.
        return fail('composition_failed', 'growth seam has shaped nodes but road shaping is unavailable')
    end
    if shaping then
        for _,endpoint in ipairs({pa,pb}) do
            if endpoint.connector then
                for _,p in ipairs(endpoint.connector.transition.surfaces) do locked[key(p.x,p.z)] = true; plain[key(p.x,p.z)] = true end
            end
        end
        local input = {}
        for i,p in ipairs(surface_list) do
            local col = terrain.get_column(p.x,p.z)
            local entry = type(col) == 'table' and col.status == 'ok' and type(col.band) == 'table'
                and col.band[p.y-col.ground_y]
            if type(entry) ~= 'table' or entry.kind == 'natural' and materials.is_road_full(entry.material) then
                locked[key(p.x,p.z)] = true
            end
            local f = fixed[key(p.x,p.z)]
            input[i] = {x=p.x,y=p.y,z=p.z,locked=locked[key(p.x,p.z)] == true}
            if f then input[i].name = f.name; input[i].param2 = f.param2 end
        end
        local ok, layout = pcall(shapes.layout, input)
        -- The strict half-node layout is preferred; a relaxed layout accepts one
        -- full-block step at a locked join. It is tried only when strict finds none.
        if ok and layout == nil then ok, layout = pcall(shapes.layout, input, {relaxed = true}) end
        if ok and type(layout) == 'table' then ok, layout = pcall(materials.skin, layout, config.biome_at) end
        if not (ok and type(layout) == 'table') and next(fixed) then
            -- Full blocks beside a fixed slab or stair could leave a step above
            -- half a node, so a failed layout cannot fall back here.
            return fail('composition_failed', 'no road shape fits the fixed growth seam shapes')
        end
        if ok and type(layout) == 'table' then
            for _,q in ipairs(layout) do
                local name = q.name
                if plain[key(q.x,q.z)] and materials.kind_of(name) == 'full' then name = materials.default.full end
                if not materials.is_road_full(name) or name ~= materials.default.full then shaped[key(q.x,q.z)] = {name=name, param2=q.param2} end
            end
        end
    end
    -- Track cells: one-node-wide, checked against the roads either side, shaped by their neighbours
    -- along the path and not part of the layout above (it fails when lanes lie side by side).
    if track then
        local ok,why=tracks.check(track.path,seam_map,far_map)
        if not ok then return fail('composition_failed',why) end
        -- A footbridge's deck cells float over open air or water, beyond the surveyed band. The search read
        -- the nodes it stands on and under (route.deck_nodes); each cell becomes a one-column terrain.
        local ordinary={}
        for _,c in ipairs(track.path) do
            if c.deck then
                local band={}
                for o=0,4 do
                    band[o]=route.deck_nodes and route.deck_nodes[c.x..':'..(c.y-1+o)..':'..c.z]
                    if type(band[o])~='table' then return fail('composition_failed','footbridge nodes missing',c) end
                end
                deck_columns[key(c.x,c.z)]={status='ok',ground_y=c.y-1,band=band}
            else ordinary[#ordinary+1]=c end
        end
        local cells,err=edges.check_surfaces(terrain,ordinary,config.road_material)
        if not cells then return fail('composition_failed','track rejected: '..tostring(err.reason),err.position) end
        local skinned
        skinned,why=materials.skin(tracks.layout(track.path),config.biome_at)
        if not skinned then return fail('composition_failed','track shapes unavailable: '..tostring(why)) end
        for i,q in ipairs(skinned) do
            if #surface_list>=50000 then return fail('composition_budget','surface allocation limit reached',q) end
            local p={x=q.x,y=q.y,z=q.z}
            surfaces[key(p.x,p.z)]=p; surface_list[#surface_list+1]=p
            if q.name~=materials.default.full and not track.path[i].deck then shaped[key(q.x,q.z)]={name=q.name,param2=q.param2} end
        end
    end
    local writes, expectations = {}, {}
    local preserved={}
    if growth then
        for _,p in ipairs(request.start_seam.preserved) do preserved[p.x..':'..p.y..':'..p.z]=p end
    end
    local counts = {road_count=0, fill_count=0, clear_count=0, cut_count=0, write_count=0}
    local function expect(p,y,entry)
        expectations[#expectations+1] = {x=p.x,y=y,z=p.z,kind=entry.kind,
            material=entry.material,node_param2=entry.node_param2,protected=entry.protected}
    end
    local function write(p,y,kind,material,entry)
        local noop = kind == 'air' and entry.kind == 'air'
            or kind == 'road' and (entry.material == config.road_material or materials.is_road_full(entry.material)) and entry.kind == 'natural'
            or kind == 'fill' and entry.material == material and entry.kind == 'natural'
        if noop then return true end
        if #writes >= cap then return false end
        local w = {x=p.x,y=y,z=p.z,kind=kind,material=material}
        local s = kind == 'road' and shaped[key(p.x,p.z)]
        if s then w.name = s.name; w.param2 = s.param2 end
        writes[#writes+1] = w
        local count_key = kind == 'air' and 'clear_count' or kind == 'deck' and 'road_count' or kind..'_count'
        counts[count_key] = counts[count_key] + 1
        if kind == 'air' and entry.kind == 'natural' then counts.cut_count = counts.cut_count+1 end
        return true
    end
    for _,p in ipairs(surface_list) do
        local deck = deck_columns[key(p.x,p.z)]
        local col = deck or terrain.get_column(p.x,p.z)
        if type(col)~='table' or col.status~='ok' then return fail('composition_failed','transition terrain unavailable',p) end
        local g,r = col.ground_y,p.y
        local first = r <= g and r-1 or g
        local last = r+3
        local edge=col.band[r+3-g]
        local beyond=col.band[r+4-g]
        if edge and edge.kind=='replaceable' and TALL_TOP[edge.material]
            and beyond and beyond.kind=='replaceable' and beyond.material==TALL_TOP[edge.material] then
            last=r+4
        end
        for y=first,last do
            local entry = col.band[y-g]
            if type(entry) ~= 'table' then return fail('composition_failed', 'missing semantic expectation', {x=p.x,y=y,z=p.z}) end
            if constraints and constraints.preserved[p.x..':'..y..':'..p.z] then
                return fail('composition_failed','operation intersects preserved connector',{x=p.x,y=y,z=p.z})
            end
            local exact=preserved[p.x..':'..y..':'..p.z]
            -- Thin snow in recorded clearance is cleared by an ordinary air write;
            -- the exact expectation stays and tolerates either outcome.
            local snowed=exact and exact.name=='air' and entry.kind=='replaceable'
                and entry.material==seam.THIN_SNOW
            if exact and not (entry.kind=='air' and exact.name=='air' or snowed
                or entry.kind=='natural' and (entry.material==seam.canonical(exact.name) or seam.matches_node(exact,
                    {name=entry.material,param2=entry.node_param2 or 0},preserved))) then
                return fail('seam_changed','survey and exact seam node differ',{x=p.x,y=y,z=p.z})
            end
            if not exact then expect(p,y,entry) end
            local kind,material
            if y==r and deck then kind,material='deck',tracks.DECK_MATERIAL
            elseif y==r then kind='road'
            elseif y>r then kind='air'
            elseif r>g and y>g then kind='fill'; material=col.fill_material or col.material end
            local noop=kind=='air' and entry.kind=='air'
                or kind=='road' and entry.kind=='natural' and (entry.material==config.road_material or materials.is_road_full(entry.material))
                or kind=='road' and exact and entry.kind=='natural' and entry.material==seam.canonical(exact.name)
                    and (entry.node_param2 or 0)==exact.param2
                or kind=='fill' and entry.kind=='natural' and entry.material==material
            if exact and kind and not noop and not (snowed and kind=='air') then
                return fail('composition_failed','required operation intersects preserved seam',{x=p.x,y=y,z=p.z})
            end
            if kind and (not exact or snowed) and not write(p,y,kind,material,entry) then
                return fail('write_budget', 'deduplicated write limit exceeded', {x=p.x,y=y,z=p.z}, {limit=cap,observed=#writes+1})
            end
        end
    end
    if growth then
        for _,p in ipairs(request.start_seam.preserved) do expectations[#expectations+1]=copy(p) end
    end
    if has_connector then
        local function k(p) return p.x..':'..p.y..':'..p.z end
        local expected, written = {}, {}
        for _,p in ipairs(expectations) do expected[k(p)]=p end
        for _,p in ipairs(writes) do written[k(p)]=p end
        for _,endpoint in ipairs({pa,pb}) do
            local c=endpoint.connector
            if c then
                local columns, recorded_expectations, recorded_writes = {}, {}, {}
                for _,p in ipairs(c.transition.surfaces) do columns[key(p.x,p.z)]=true end
                for _,p in ipairs(c.transition.expectations) do recorded_expectations[k(p)]=p end
                for _,p in ipairs(c.transition.writes) do recorded_writes[k(p)]=p end
                for _,name in ipairs({'expectations','writes'}) do
                    local map=name=='writes' and written or expected
                    for _,p in ipairs(c.transition[name]) do
                        local q=map[k(p)]
                        if not q or q.kind~=p.kind or q.material~=p.material
                            or (name=='expectations' and (q.protected~=p.protected or q.node_param2~=p.node_param2)) then
                            return fail('composition_failed','transition operation differs from surveyed terrain',p)
                        end
                    end
                end
                for _,p in ipairs(expectations) do
                    if columns[key(p.x,p.z)] and not recorded_expectations[k(p)] then
                        return fail('composition_failed','transition expectation is missing',p)
                    end
                end
                for _,p in ipairs(writes) do
                    if columns[key(p.x,p.z)] and not recorded_writes[k(p)] then
                        return fail('composition_failed','transition write is missing',p)
                    end
                end
                for _,p in ipairs(c.preserved) do
                    local old=expected[k(p)]
                    if old then
                        if old.name~=p.name or old.param2~=p.param2 or old.has_metadata~=p.has_metadata
                            or old.protected~=p.protected then return fail('composition_failed','preserved expectations conflict',p) end
                    else local q=copy(p); expectations[#expectations+1]=q; expected[k(p)]=q end
                end
            end
        end
    end
    if terminal then
        local function id(p) return p.x..':'..p.y..':'..p.z end
        local expected,written={},{}
        for i,p in ipairs(expectations) do
            if expected[id(p)] then return fail('composition_failed','duplicate approach expectation',p) end
            expected[id(p)]={index=i,node=p}
        end
        for i,p in ipairs(writes) do
            if written[id(p)] then return fail('composition_failed','duplicate approach write',p) end
            written[id(p)]={index=i,node=p}
        end
        for _,p in ipairs(dock_evidence.expectations) do
            local old=expected[id(p)]
            if old then
                if old.node.name~=nil then return fail('composition_failed','dock evidence overlaps preserved seam',p) end
                local ok,c=pcall(config.dock_classify,{name=p.name,param2=p.param2},false)
                if not ok or type(c)~='table' or c.kind~=old.node.kind or c.material~=old.node.material
                    or (old.node.node_param2~=nil and c.node_param2~=old.node.node_param2)
                    or old.node.protected~=false then
                    return fail('composition_failed','dock and approach observations conflict',p)
                end
                expectations[old.index]=copy(p)
            else
                if #expectations>=50000 then return fail('composition_budget','expectation allocation limit reached',p) end
                expectations[#expectations+1]=copy(p)
                expected[id(p)]={index=#expectations,node=p}
            end
        end
        local landing={}
        for i=1,3 do local p=dock_evidence.deck[i]; landing[key(p.x,p.z)]=true end
        for i,p in ipairs(dock_evidence.deck) do
            local existing=surfaces[key(p.x,p.z)]
            if direct then
                if existing then return fail('composition_failed','direct dock overlaps approach',p) end
            elseif i<=3 then
                if not existing or existing.y~=p.y then return fail('composition_failed','incomplete landing join',p) end
            elseif existing then return fail('composition_failed','approach overlaps dock beyond landing',p) end
            if not direct and i>3 then
                for _,d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                    local k=key(p.x+d[1],p.z+d[2])
                    if surfaces[k] and not landing[k] then
                        return fail('composition_failed','approach touches dock beyond landing',p)
                    end
                end
            end
            local old=written[id(p)]
            if old then
                if i>3 or old.node.kind~='road' or old.node.name~=nil or old.node.param2~=nil then
                    return fail('composition_failed','conflicting dock write',p)
                end
                writes[old.index]={x=p.x,y=p.y,z=p.z,kind='dock',material=terminal.material}
            else
                if #writes>=cap then return fail('write_budget','deduplicated write limit exceeded',p) end
                writes[#writes+1]={x=p.x,y=p.y,z=p.z,kind='dock',material=terminal.material}
            end
        end
    end
    if bridge then
        local function id(p) return p.x..':'..p.y..':'..p.z end
        local expected,written={},{}
        for i,p in ipairs(expectations) do
            if expected[id(p)] then return fail('composition_failed','duplicate approach expectation',p) end
            expected[id(p)]={index=i,node=p}
        end
        for _,p in ipairs(writes) do
            if written[id(p)] then return fail('composition_failed','duplicate approach write',p) end
            written[id(p)]=p
        end
        for _,p in ipairs(bridge_evidence.expectations) do
            local old=expected[id(p)]
            if old then
                if old.node.name~=nil then return fail('composition_failed','bridge evidence overlaps preserved seam',p) end
                local ok,c=pcall(config.bridge_classify,{name=p.name,param2=p.param2},false)
                if not ok or type(c)~='table' or c.kind~=old.node.kind or c.material~=old.node.material
                    or (old.node.node_param2~=nil and c.node_param2~=old.node.node_param2)
                    or old.node.protected~=false then
                    return fail('composition_failed','bridge and approach observations conflict',p)
                end
                expectations[old.index]=copy(p)
            else
                if #expectations>=50000 then return fail('composition_budget','expectation allocation limit reached',p) end
                expectations[#expectations+1]=copy(p)
                expected[id(p)]={index=#expectations,node=p}
            end
        end
        local function add(p,kind,material)
            if written[id(p)] then return fail('composition_failed','conflicting bridge write',p) end
            if #writes>=cap then return fail('write_budget','deduplicated write limit exceeded',p) end
            local w={x=p.x,y=p.y,z=p.z,kind=kind,material=material}
            writes[#writes+1]=w; written[id(w)]=w
            if kind=='air' then counts.clear_count=counts.clear_count+1 end
            return true
        end
        for _,p in ipairs(bridge_evidence.deck) do
            local ok,err=add(p,'deck',bridge.material)
            if not ok then return nil,err end
            -- Replaceable plants or snow above the deck are cleared like road headroom.
            for y=p.y+1,p.y+3 do
                local e=expected[p.x..':'..y..':'..p.z]
                local ok2,c=pcall(config.bridge_classify,{name=e.node.name,param2=e.node.param2},false)
                if not ok2 or type(c)~='table' then return fail('composition_failed','bridge headroom is unclassified',e.node) end
                if c.kind=='replaceable' then
                    local ok3,err3=add({x=p.x,y=y,z=p.z},'air')
                    if not ok3 then return nil,err3 end
                end
            end
        end
        -- The lower half of a two-node plant under the deck loses its top to the plank.
        for _,p in ipairs(bridge_evidence.clears) do
            local ok,err=add(p,'air')
            if not ok then return nil,err end
        end
    end
    if #expectations>50000 then return fail('composition_budget','expectation allocation limit reached',nil,{limit=50000,observed=#expectations}) end
    -- Optional mile marker (never fatal): one wall post beside the middle of a
    -- plain growth leg. It is kept apart from writes and expectations; the
    -- builder rechecks it against the world and silently drops it if it is stale.
    local marker
    if growth and not terminal and not bridge and not track and type(config.marker_node)=='string' then
        local ok,m=pcall(plans.marker,terrain,route,surfaces,request.start_seam.surfaces,config.marker_node)
        if ok then marker=m end
    end
    table.sort(writes,sort_nodes); table.sort(expectations,sort_nodes)
    counts.write_count = #writes
    local metrics = copy(route.metrics)
    for k,v in pairs(counts) do metrics[k]=v end
    local parameters = {}
    for k,v in pairs(route.parameters) do
        if k ~= "road_material" then parameters[k] = copy(v) end
    end
    parameters.road_material = config.road_material
    -- Store only observations proven necessary for this geometry. Discovery
    -- includes entire columns, including potentially deep, irrelevant seabed.
    local saved_request,saved_dock,saved_bridge
    if bridge then
        saved_bridge={}
        for k,v in pairs(bridge) do if k~='observations' then saved_bridge[k]=copy(v) end end
        saved_bridge.observations={}
        for _,p in ipairs(bridge_evidence.expectations) do
            local q=copy(p)
            local c=config.bridge_classify({name=q.name,param2=q.param2},false)
            q.kind,q.material=c.kind,c.material
            saved_bridge.observations[#saved_bridge.observations+1]=q
        end
        saved_request={}
        for k,v in pairs(request) do if k~='bridge' then saved_request[k]=copy(v) end end
        saved_request.bridge=copy(saved_bridge)
    elseif terminal then
        saved_dock={}
        for k,v in pairs(terminal) do if k~='observations' then saved_dock[k]=copy(v) end end
        saved_dock.observations={}
        for _,p in ipairs(dock_evidence.expectations) do
            local q=copy(p)
            local c=config.dock_classify({name=q.name,param2=q.param2},false)
            q.kind,q.material=c.kind,c.material
            saved_dock.observations[#saved_dock.observations+1]=q
        end
        saved_request={}
        for k,v in pairs(request) do if k~='terminal_dock' then saved_request[k]=copy(v) end end
        saved_request.terminal_dock=copy(saved_dock)
    else saved_request=copy(request) end
    return {version=track and 6 or bridge and 5 or terminal and 4 or growth and 3 or has_connector and 2 or 1, seam_version=growth and 1 or nil,
        connector_version=has_connector and 1 or nil, planner_version=1, raster_version=1, owner=terrain.owner,
        request=saved_request, endpoints=copy(request.provenance), survey_bounds=copy(terrain.bounds),
        centerline=copy(route.centerline), headings=copy(route.headings), parameters=parameters,
        cost=route.cost, metrics=metrics, writes=writes, expectations=expectations,
        marker=marker,
        dock=terminal and {geometry=saved_dock} or nil,
        bridge=bridge and {geometry=saved_bridge,far=bridge_far} or nil,
        track=track and copy(track) or nil}
end
return plans
