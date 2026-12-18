-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure geometry only. This does not validate terrain or authorize construction.
local dock = {}
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
local LIMIT = 31000
local function integer(n)
    return type(n) == 'number' and n == math.floor(n) and math.abs(n) <= LIMIT
end

-- Derive the deck and the independently required broad-water footprint from
-- the version 1 discovery contract. Never trust a supplied footprint or heading.
function dock.footprints(candidate)
    if type(candidate) ~= 'table' or (candidate.version ~= 1 and candidate.version ~= 2)
        or candidate.material ~= 'mcl_core:wood' or candidate.width ~= 3
        or not integer(candidate.water_y) or not integer(candidate.deck_y)
        or candidate.deck_y ~= candidate.water_y + 1
        or not integer(candidate.first_water_row) or candidate.first_water_row < (candidate.version == 2 and 2 or 1)
        or candidate.first_water_row > 4 or candidate.length ~= candidate.first_water_row + 10
        or (candidate.version == 2 and (not integer(candidate.broad_water_row)
            or candidate.broad_water_row < candidate.first_water_row or candidate.broad_water_row > candidate.first_water_row + 2))
        or type(candidate.landing) ~= 'table' or not integer(candidate.landing.x)
        or not integer(candidate.landing.y) or not integer(candidate.landing.z)
        or (candidate.version == 1 and candidate.landing.y ~= candidate.deck_y)
        or (candidate.version == 2 and (candidate.deck_start_row ~= 2
            or (candidate.deck_y ~= candidate.landing.y and candidate.deck_y ~= candidate.landing.y + 1)))
        or type(candidate.direction) ~= 'table' then
        return nil, 'invalid dock geometry'
    end
    local dx, dz = candidate.direction.x, candidate.direction.z
    local heading
    if dx == 1 and dz == 0 then heading = 0
    elseif dx == 0 and dz == 1 then heading = 2
    elseif dx == -1 and dz == 0 then heading = 4
    elseif dx == 0 and dz == -1 then heading = 6
    else return nil, 'invalid dock direction' end
    if candidate.arrival_heading ~= heading then return nil, 'invalid dock heading' end
    local lx, lz = -dz, dx
    local deck, water = {}, {}
    local function append(out, row, side, y)
        local x = candidate.landing.x + dx * row + lx * side
        local z = candidate.landing.z + dz * row + lz * side
        if not integer(x) or not integer(z) then return false end
        out[#out + 1] = {x=x, y=y, z=z}
        return true
    end
    for row=candidate.version == 2 and 2 or 0,candidate.length-1 do for side=-1,1 do
        if not append(deck, row, side, candidate.deck_y) then return nil, 'dock outside coordinate limits' end
    end end
    local broad=candidate.version == 2 and candidate.broad_water_row or candidate.first_water_row
    for row=broad,broad+13 do for side=-4,4 do
        if not append(water, row, side, candidate.water_y) then return nil, 'dock outside coordinate limits' end
    end end
    return {deck=deck, broad_water=water}
end

-- Independently derive the evidence needed by a terminal plan. The discovery
-- result contains whole survey columns, most of which are irrelevant. Do not
-- carry that unbounded surplus into construction. The caller must also recheck
-- natural light at each returned column top during the final preflight.
function dock.evidence(candidate, bounds, classify)
    local footprint, why = dock.footprints(candidate)
    if not footprint then return nil, why end
    if type(bounds)~='table' or not integer(bounds.min_y) or not integer(bounds.max_y)
        or bounds.min_y>candidate.water_y-1 or bounds.max_y<candidate.deck_y+3
        or type(classify)~='function' or type(candidate.observations)~='table'
        or #candidate.observations>200000 then return nil, 'invalid dock evidence bounds' end
    for _,axis in ipairs({'x','z'}) do
        if not integer(bounds['min_'..axis]) or not integer(bounds['max_'..axis])
            or bounds['min_'..axis]>bounds['max_'..axis] then return nil, 'invalid dock evidence bounds' end
    end
    for _,list in ipairs({footprint.deck,footprint.broad_water}) do
        for _,p in ipairs(list) do
            if p.x<bounds.min_x or p.x>bounds.max_x or p.z<bounds.min_z or p.z>bounds.max_z then
                return nil, 'dock evidence outside bounds'
            end
        end
    end
    local count=0
    for k in pairs(candidate.observations) do
        if type(k)~='number' or k~=math.floor(k) or k<1 or k>#candidate.observations then
            return nil, 'invalid dock observation array'
        end
        count=count+1
    end
    if count~=#candidate.observations then return nil, 'invalid dock observation array' end
    local function key(x,y,z) return x..':'..y..':'..z end
    local observations={}
    for _,p in ipairs(candidate.observations) do
        if type(p)~='table' or not integer(p.x) or not integer(p.y) or not integer(p.z)
            or type(p.name)~='string' or not integer(p.param2) or p.param2<0 or p.param2>255
            or type(p.has_metadata)~='boolean' or type(p.has_timer)~='boolean'
            or type(p.protected)~='boolean' then return nil, 'invalid dock observation' end
        local id=key(p.x,p.y,p.z)
        if observations[id] then return nil, 'duplicate dock observation' end
        observations[id]=p
    end
    local selected, tops, selected_index={}, {}, {}
    local function get(x,y,z)
        local id=key(x,y,z)
        local p=observations[id]
        if not p or p.has_metadata or p.has_timer or p.protected then return nil end
        local ok,c=pcall(classify,{name=p.name,param2=p.param2},false)
        if not ok or type(c)~='table' or c.kind~=p.kind or c.material~=p.material then return nil end
        if not selected_index[id] then
            if #selected>=50000 then return nil end
            selected_index[id]=true
            selected[#selected+1]={x=x,y=y,z=z,name=p.name,param2=p.param2,
                has_metadata=false,has_timer=false,protected=false}
        end
        return p
    end
    local dx,dz=candidate.direction.x,candidate.direction.z
    local lx,lz=-dz,dx
    local w=candidate.water_y
    local function column(row,side,water_only)
        local x=candidate.landing.x+dx*row+lx*side
        local z=candidate.landing.z+dz*row+lz*side
        local base=get(x,w,z)
        if not base then return nil end
        local water=base.name=='mcl_core:water_source' and base.kind=='water'
        local above=get(x,w+1,z)
        if not above then return nil end
        local ground
        if water then
            if above.kind~='air' then return nil end
        else
            if water_only then return nil end
            if above.kind=='natural' and base.kind=='natural' then ground=w+1
            elseif above.kind=='air' and base.kind=='natural' then
                local support=get(x,w-1,z)
                if not support or support.kind~='natural' then return nil end
                ground=w
            else return nil end
        end
        for y=w+2,bounds.max_y do
            local p=get(x,y,z)
            if not p or p.kind~='air' then return nil end
        end
        tops[#tops+1]={x=x,y=bounds.max_y,z=z}
        return water and 'water' or 'land', ground
    end
    for row=candidate.version == 2 and 2 or 0,candidate.first_water_row-1 do
        local all_water=true
        for side=-1,1 do
            local kind=column(row,side,false)
            if not kind or (row==0 and kind~='land') then return nil, 'invalid dock transition' end
            if kind~='water' then all_water=false end
        end
        if row>(candidate.version == 2 and 1 or 0) and all_water then return nil, 'incorrect first water row' end
    end
    local broad=candidate.version == 2 and candidate.broad_water_row or candidate.first_water_row
    for row=candidate.first_water_row,broad-1 do
        for side=-1,1 do
            if not column(row,side,true) then return nil, 'invalid dock water evidence' end
        end
    end
    for row=broad,broad+13 do
        for side=-4,4 do
            if not column(row,side,true) then return nil, 'invalid broad water evidence' end
        end
    end
    return {deck=footprint.deck, broad_water=footprint.broad_water, expectations=selected, light_checks=tops}
end
-- Authenticate the straight existing road cap independently of discovery.
-- The dock starts beyond its forward brush cap and never rewrites a seam node.
function dock.direct_join(candidate, patch)
    local footprint, why = dock.footprints(candidate)
    if not footprint or candidate.version ~= 2 then return nil, why or 'not a direct dock' end
    if type(patch) ~= 'table' or type(patch.endpoint) ~= 'table'
        or patch.endpoint.x ~= candidate.landing.x or patch.endpoint.y ~= candidate.landing.y
        or patch.endpoint.z ~= candidate.landing.z or patch.heading ~= candidate.arrival_heading
        or type(patch.surfaces) ~= 'table' or type(patch.preserved) ~= 'table' then
        return nil, 'invalid direct dock seam'
    end
    local dx,dz = candidate.direction.x,candidate.direction.z
    local surfaces, nodes = {}, {}
    for _,p in ipairs(patch.surfaces) do
        if type(p) ~= 'table' or not integer(p.x) or not integer(p.y) or not integer(p.z) then
            return nil, 'invalid direct dock surface'
        end
        surfaces[p.x..':'..p.z] = p
    end
    for _,p in ipairs(patch.preserved) do
        if type(p) ~= 'table' or not integer(p.x) or not integer(p.y) or not integer(p.z) then
            return nil, 'invalid direct dock node'
        end
        nodes[p.x..':'..p.y..':'..p.z] = p
    end
    local front = {}
    for side=-1,1 do
        local x,z = candidate.landing.x+dx-dz*side,candidate.landing.z+dz+dx*side
        local id=x..':'..z
        local p,n=surfaces[id],nodes[x..':'..candidate.landing.y..':'..z]
        if not p or p.y ~= candidate.landing.y or not n or not materials.is_road_full(n.name)
            or (n.param2 or 0) ~= 0 then return nil, 'direct dock requires a full road cap' end
        front[id]=true
    end
    for _,p in ipairs(footprint.deck) do
        if surfaces[p.x..':'..p.z] then return nil, 'direct dock overlaps seam' end
        for _,d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
            local id=(p.x+d[1])..':'..(p.z+d[2])
            if surfaces[id] and not front[id] then return nil, 'direct dock touches seam beyond cap' end
        end
    end
    return true
end
return dock
