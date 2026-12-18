-- SPDX-License-Identifier: GPL-3.0-or-later
local materials=dofile('src/road_materials.lua')
local surface=dofile('src/surface.lua')
local shapes=dofile('src/road_shapes.lua')
local build=dofile('src/build.lua')
local raster=dofile('src/raster.lua')
local edges=dofile('src/edges.lua')
local fixture=dofile('tests/terrain.lua')
assert(edges.set_raster(raster))

-- Family table: cobble first, every family resolves a full, slab and stair, and no
-- other family's full block classifies as natural ground (cobble is the existing
-- exception: surface.lua treats it as ground so roads can cross old roads).
assert(materials.default.full=='mcl_core:cobble' and materials.families[1]==materials.default)
local seen={}
-- Blocks that occur as natural ground in VoxeLibre worldgen (see surface.lua).
local worldgen={}
for _,n in ipairs({'mcl_core:stone','mcl_core:sandstone','mcl_core:redsandstone','mcl_core:granite',
    'mcl_core:andesite','mcl_core:diorite','mcl_core:coarse_dirt','mcl_core:dirt','mcl_core:gravel',
    'mcl_mud:mud','mcl_colorblocks:hardened_clay','mcl_core:podzol','mcl_core:clay','mcl_core:sandstonesmooth','mcl_core:sandstonesmooth2'}) do worldgen[n]=true end
for _,f in ipairs(materials.families) do
    assert(type(f.id)=='string' and not seen[f.id]); seen[f.id]=true
    assert(type(f.full)=='string' and type(f.slab)=='string' and type(f.stair)=='string')
    assert(materials.family_of(f.full)==f and materials.is_road_full(f.full))
    assert(materials.family_of(f.slab)==f and materials.is_road_slab(f.slab))
    assert(materials.family_of(f.stair)==f and materials.is_road_stair(f.stair))
    assert(not materials.is_road_slab(f.full) and not materials.is_road_full(f.stair))
    if f~=materials.default then
        assert(not worldgen[f.full], f.full)
        assert(surface.classify({name=f.full},false).kind=='natural', f.full)
        assert(materials.family_of(f.full)~=materials.default)
    end
end
assert(#materials.families==8)
-- Survey: a non-cobble road column is recognised ground, its slab and stair obstacles like cobble's.
for _,f in ipairs(materials.families) do
    for _,name in ipairs({f.slab,f.stair}) do
        assert(surface.classify({name=name},false).kind==surface.classify({name='mcl_stairs:slab_cobble'},false).kind)
    end
end
do
    local bounds={min_x=0,max_x=0,min_z=0,max_z=0,min_y=0,max_y=12}
    local access={get_node=function(p) return {name=p.y<=5 and 'mcl_core:stonebrick' or 'air'} end,
        has_metadata=function() return false end,is_protected=function() return false end,
        get_natural_light=function() return 15 end}
    local snap=assert(surface.inspect(bounds,'alice',access))
    local col=snap.get_column(0,0)
    assert(col.status=='ok' and col.ground_y==5 and col.material=='mcl_core:stonebrick' and col.band[0].kind=='natural')
end
assert(not materials.is_road('mcl_core:sandstonesmooth2'))
assert(materials.is_default_full('mcl_core:cobble') and materials.is_default_slab('mcl_stairs:slab_cobble')
    and materials.is_default_stair('mcl_stairs:stair_cobble') and materials.is_default_road('mcl_core:cobble'))
assert(not materials.is_default_full('mcl_core:stonebrick') and not materials.is_default_road('mcl_stairs:slab_stonebrick'))
assert(not materials.is_road('mcl_core:stone') and not materials.is_road(nil) and not materials.family_of(5))
assert(not materials.is_road_full('mcl_stairs:slab_cobble_top'))
assert(materials.shape_ok('mcl_core:stonebrick',0) and not materials.shape_ok('mcl_core:stonebrick',1))
assert(materials.shape_ok('mcl_stairs:stair_stonebrick',3) and not materials.shape_ok('mcl_stairs:stair_stonebrick',4))
assert(not materials.shape_ok('mcl_stairs:slab_stonebrick',1) and not materials.shape_ok('mcl_core:stone',0))

-- Fixed shapes of any family keep their node name; heights follow the shape.
do
    local out=assert(shapes.layout({{x=0,y=0,z=0,locked=true},{x=1,y=0,z=0,locked=true,name='mcl_stairs:slab_stonebrick',param2=0},
        {x=2,y=1,z=0,locked=true,name='mcl_stairs:stair_stonebrick',param2=1}}))
    for _,q in ipairs(out) do
        if q.x==1 then assert(q.name=='mcl_stairs:slab_stonebrick' and q.param2==0 and q.fixed) end
        if q.x==2 then assert(q.name=='mcl_stairs:stair_stonebrick' and q.param2==1 and q.fixed) end
        if q.x==0 then assert(q.name=='mcl_core:cobble' and not q.fixed) end
    end
    local sk=assert(materials.skin(out))
    for i,q in ipairs(out) do assert(sk[i].name==q.name and sk[i].param2==q.param2) end
    assert(not shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_stairs:slab_stonebrick',param2=2}}))
    assert(not shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_core:stone',param2=0}}))
end

-- Skinning returns today's cobble layout, deterministically.
local columns={{x=0,y=0,z=0},{x=1,y=1,z=0},{x=2,y=2,z=0},{x=3,y=2,z=0},{x=0,y=0,z=1,locked=true}}
local layout=assert(shapes.layout(columns))
local skinned=assert(materials.skin(layout))
assert(#skinned==#layout)
local kinds={}
for i,q in ipairs(layout) do
    local s=skinned[i]
    assert(s.x==q.x and s.y==q.y and s.z==q.z and s.name==q.name and s.param2==q.param2)
    kinds[materials.kind_of(q.name)]=true
end
assert(kinds.full and kinds.slab)
local again=assert(materials.skin(layout))
for i,s in ipairs(skinned) do assert(again[i].name==s.name and again[i].param2==s.param2) end
assert(not materials.skin({{x=0,y=0,z=0,name='mcl_core:stone',param2=0}}))

-- Edges treat a protected road of another family like a protected cobble road.
local function protected_road(material)
    local t=fixture.rectangle(-2,6,-2,2,0)
    t:set_node(0,0,0,{kind='natural',material=material,protected=true})
    return edges.check_surfaces(t,{{x=0,y=0,z=0}},'mcl_core:cobble')
end
assert(protected_road('mcl_core:cobble'))
assert(protected_road('mcl_core:stonebrick'))
assert(not protected_road('mcl_core:dirt'))

-- Build validation accepts any family's slab, stair and full block, with the usual param2 rules.
local function built(name,param2)
    local queue,writes={},{}
    local plan={version=1,owner='alice',expectations={
        {x=0,y=-1,z=0,kind='natural',material='mcl_core:stone',protected=true},
        {x=0,y=0,z=0,kind='natural',material='mcl_core:dirt',protected=false},
        {x=0,y=1,z=0,kind='air',protected=false}},
        writes={{x=0,y=0,z=0,kind='road',name=name,param2=param2},{x=0,y=1,z=0,kind='air'}}}
    local ops={now=function() return 0 end,after=function(_,fn) queue[#queue+1]=fn end,
        load=function() end,classify=surface.classify,has_timer=function() return false end,
        access={get_node=function(p) return {name=p.y==-1 and 'mcl_core:stone' or p.y==0 and 'mcl_core:dirt' or 'air'} end,
            has_metadata=function() return false end,is_protected=function(p) return p.y==-1 end},
        write=function(pos,node) writes[#writes+1]={pos=pos,node=node} end}
    local result
    local job=build.new(plan,ops,function(e) result=e or 'success' end)
    if not job then return false end
    while #queue>0 do table.remove(queue,1)() end
    return result=='success', writes
end
local ok,w=built('mcl_stairs:stair_stonebrick',3)
assert(ok and w[1].node.name=='mcl_stairs:stair_stonebrick' and w[1].node.param2==3)
assert(built('mcl_core:redsandstonesmooth2',0))
assert(built('mcl_core:cobble',0))
assert(built('mcl_stairs:slab_mud_brick',0))
assert(not built('mcl_stairs:slab_stonebrick',1))
assert(not built('mcl_stairs:stair_stonebrick',4))
assert(not built('mcl_core:stone',0))
print('ok - road materials')
