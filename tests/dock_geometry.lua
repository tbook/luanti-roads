-- SPDX-License-Identifier: GPL-3.0-or-later
local geometry = dofile('src/dock_geometry.lua')
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local terrain_fixture = dofile('tests/terrain.lua')
assert(edges.set_raster(raster))
local function candidate(dx, dz, heading, k)
    return {version=1, material='mcl_core:wood', width=3, water_y=2, deck_y=3,
        first_water_row=k, length=k+10, landing={x=10,y=3,z=-7},
        direction={x=dx,z=dz}, arrival_heading=heading}
end
local function key(p) return p.x..':'..p.y..':'..p.z end
for _, direction in ipairs({{1,0,0},{0,1,2},{-1,0,4},{0,-1,6}}) do
    local dx,dz=direction[1],direction[2]
    local clipped=assert(raster.terminal_segment({x=-4*dx,y=2,z=-4*dz},{x=0,y=3,z=0}))
    local landing=0
    for _,p in ipairs(clipped.columns) do
        local along=p.x*dx+p.z*dz
        assert(along<=0)
        if along==0 then assert(p.y==3); landing=landing+1 end
    end
    assert(landing==3)
    local terrain=terrain_fixture.rectangle(-8,8,-8,8,0)
    for side=-1,1 do
        local x,z=dx*5-dz*side,dz*5+dx*side
        terrain.columns[x..':'..z].status='water'
    end
    local edge=edges.evaluate(terrain,{x=0,y=0,z=0},{i=0,j=0},direction[3],
        {road_material='mcl_core:cobble',terminal_goal={x=dx*4,y=1,z=dz*4,heading=direction[3]}})
    assert(edge.ok,edge.reason)
    for _,p in ipairs(edge.segment.columns) do assert((p.x-4*dx)*dx+(p.z-4*dz)*dz<=0) end
    local bad=edges.evaluate(terrain,{x=0,y=0,z=0},{i=0,j=0},direction[3],
        {terminal_goal={x=dx*4,y=2,z=dz*4,heading=direction[3]}})
    assert(not bad.ok)
    for k=1,4 do
        local c = candidate(direction[1],direction[2],direction[3],k)
        local f = assert(geometry.footprints(c))
        assert(#f.deck == 3*(k+10) and #f.broad_water == 126)
        local seen = {}
        for _, p in ipairs(f.deck) do assert(not seen[key(p)]); seen[key(p)]=true end
        for row=0,k+9 do for side=-1,1 do
            local p={x=10+direction[1]*row-direction[2]*side,y=3,
                z=-7+direction[2]*row+direction[1]*side}
            assert(seen[key(p)])
        end end
        seen = {}
        for _, p in ipairs(f.broad_water) do assert(not seen[key(p)]); seen[key(p)]=true end
        for row=k,k+13 do for side=-4,4 do
            local p={x=10+direction[1]*row-direction[2]*side,y=2,
                z=-7+direction[2]*row+direction[1]*side}
            assert(seen[key(p)])
        end end
    end
end
assert(not raster.terminal_segment({x=-4,y=0,z=-4},{x=0,y=0,z=0}))
local mutations = {
    function(c) c.version=2 end, function(c) c.material='default:wood' end,
    function(c) c.width=4 end, function(c) c.water_y=0/0 end,
    function(c) c.deck_y=4 end, function(c) c.landing.y=2 end,
    function(c) c.first_water_row=0 end, function(c) c.first_water_row=5 end,
    function(c) c.length=12 end, function(c) c.direction={x=1,z=1} end,
    function(c) c.arrival_heading=2 end, function(c) c.landing.x=31000 end,
}
for _, mutate in ipairs(mutations) do
    local c=candidate(1,0,0,1); mutate(c); assert(not geometry.footprints(c))
end
assert(not geometry.footprints(nil))
-- Evidence is derived from the geometry, never from a claimed footprint.
local surface = dofile('src/surface.lua')
for _, direction in ipairs({{1,0,0},{0,1,2},{-1,0,4},{0,-1,6}}) do
    local c=candidate(direction[1],direction[2],direction[3],2)
    c.observations={}
    local nodes={}
    local function add(row,side,y,name)
        local p={x=10+direction[1]*row-direction[2]*side,y=y,
            z=-7+direction[2]*row+direction[1]*side,name=name,param2=0,
            has_metadata=false,has_timer=false,protected=false}
        local classification=surface.classify({name=name,param2=0},false)
        p.kind,p.material=classification.kind,classification.material
        c.observations[#c.observations+1]=p; nodes[key(p)]=p
    end
    for row=0,15 do for side=-4,4 do
        if row>=2 or math.abs(side)<=1 then
            for y=1,7 do
                local land=row==0 or row==1 and side==0
                local name=y==1 and 'mcl_core:stone' or y==2 and (land and 'mcl_core:dirt' or 'mcl_core:water_source') or 'air'
                add(row,side,y,name)
            end
        end
    end end
    local bounds={min_x=-20,max_x=40,min_z=-40,max_z=30,min_y=1,max_y=7}
    local e=assert(geometry.evidence(c,bounds,surface.classify))
    assert(#e.light_checks==132 and #e.deck==36)
    -- A direct dock begins beyond the preserved road cap. Its evidence does
    -- not inspect or reinterpret authored road columns as natural shoreline.
    c.version,c.deck_start_row,c.landing.y,c.broad_water_row=2,2,2,2
    local direct=assert(geometry.evidence(c,bounds,surface.classify))
    assert(#direct.deck==30 and #direct.light_checks==126)
    for _,p in ipairs(direct.expectations) do
        assert((p.x-10)*direction[1]+(p.z+7)*direction[2]>=2)
    end
    local patch={endpoint={x=10,y=2,z=-7},heading=direction[3],surfaces={},preserved={}}
    for side=-1,1 do
        local x,z=10+direction[1]-direction[2]*side,-7+direction[2]+direction[1]*side
        patch.surfaces[#patch.surfaces+1]={x=x,y=2,z=z}
        patch.preserved[#patch.preserved+1]={x=x,y=2,z=z,name='mcl_core:cobble',param2=0}
    end
    assert(geometry.direct_join(c,patch))
    patch.preserved[1].name='mcl_stairs:slab_cobble'
    assert(not geometry.direct_join(c,patch))
    patch.preserved[1].name='mcl_core:cobble'
    patch.surfaces[#patch.surfaces+1]=direct.deck[1]
    assert(not geometry.direct_join(c,patch)); table.remove(patch.surfaces)
    c.deck_y=4; c.water_y=3; assert(not geometry.footprints(c))
    c.deck_y=3; c.water_y=2; c.landing.y=3; patch.endpoint.y=3
    for _,p in ipairs(patch.surfaces) do p.y=3 end
    for _,p in ipairs(patch.preserved) do p.y=3 end
    assert(geometry.direct_join(c,patch),'level deck must join')
    c.deck_start_row=1; assert(not geometry.footprints(c))
    c.version,c.deck_start_row=1,nil
    local p=nodes[(10+direction[1]*2)..':2:'..(-7+direction[2]*2)]
    p.name='mcl_core:water_flowing'; p.material=p.name
    assert(not geometry.evidence(c,bounds,surface.classify))
    p.name='mcl_core:water_source'; p.material=p.name
    p.protected=true; assert(not geometry.evidence(c,bounds,surface.classify)); p.protected=false
    p.has_timer=true; assert(not geometry.evidence(c,bounds,surface.classify)); p.has_timer=false
    p.has_metadata=true; assert(not geometry.evidence(c,bounds,surface.classify)); p.has_metadata=false
    local removed=table.remove(c.observations)
    assert(not geometry.evidence(c,bounds,surface.classify))
    c.observations[#c.observations+1]=removed
    c.observations[#c.observations+1]=removed
    assert(not geometry.evidence(c,bounds,surface.classify))
end
print('ok - terminal dock geometry tests')
