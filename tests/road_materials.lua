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
    for i,q in ipairs(out) do
        if q.fixed or materials.kind_of(q.name)~='full' then assert(sk[i].name==q.name and sk[i].param2==q.param2)
        else assert(materials.is_road_full(sk[i].name)) end
    end
    assert(not shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_stairs:slab_stonebrick',param2=2}}))
    assert(not shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_core:stone',param2=0}}))
end

-- Skinning keeps the layout's shapes; only full blocks may wear, deterministically.
local columns={{x=0,y=0,z=0},{x=1,y=1,z=0},{x=2,y=2,z=0},{x=3,y=2,z=0},{x=0,y=0,z=1,locked=true}}
local layout=assert(shapes.layout(columns))
local skinned=assert(materials.skin(layout))
assert(#skinned==#layout)
local kinds={}
for i,q in ipairs(layout) do
    local s=skinned[i]
    assert(s.x==q.x and s.y==q.y and s.z==q.z and s.param2==q.param2)
    if q.fixed or materials.kind_of(q.name)~='full' then assert(s.name==q.name)
    else assert(materials.is_road_full(s.name) and s.name==materials.skin_node(q.x,q.y,q.z,'full',q.param2)) end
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
-- Wear: deterministic per column, independent of y, rate and mix near the table.
do
    local function wear_of(x,z) local f=materials.wear_family(x,z); return f and f.id or nil end
    for _,c in ipairs({{0,0},{3,-7},{-1000,-1000},{123456,-98765}}) do
        local a=materials.wear_hash(c[1],c[2])
        assert(a==materials.wear_hash(c[1],c[2]) and a>=0 and a<16777216 and a==math.floor(a))
        assert(materials.skin_node(c[1],0,c[2],'full',0)==materials.skin_node(c[1],9,c[2],'full',0))
    end
    local total,worn,by={}, 0, {}
    local rows_ok=true
    local N=200
    local rowsig={}
    for x=0,N-1 do
        local line={}
        local wc=0
        for z=0,N-1 do
            local id=wear_of(x,z)
            total[#total+1]=id
            line[#line+1]=id and '1' or '0'
            if id then worn=worn+1; wc=wc+1; by[id]=(by[id] or 0)+1 end
        end
        local rate=wc/N
        assert(rate>=0.05 and rate<=0.25, 'row '..x..' wear rate '..rate)
        rowsig[x]=table.concat(line)
    end
    local rate=worn/(N*N)
    assert(math.abs(rate-materials.WEAR.rate)<=0.015, 'wear rate '..rate)
    assert(by.mossy_cobble/worn>0.65 and by.mossy_cobble/worn<0.75, 'mossy share '..by.mossy_cobble/worn)
    assert(by.polished_andesite/worn>0.10 and by.polished_andesite/worn<0.20)
    assert(by.stone_brick/worn>0.10 and by.stone_brick/worn<0.20)
    -- Anti-stripe: columns obey the same bounds, and no two neighbouring rows repeat.
    for z=0,N-1 do
        local wc=0
        for x=0,N-1 do if wear_of(x,z) then wc=wc+1 end end
        assert(wc/N>=0.05 and wc/N<=0.25, 'column '..z..' wear rate '..wc/N)
    end
    for x=0,N-2 do assert(rowsig[x]~=rowsig[x+1], 'rows '..x..' and '..(x+1)..' repeat') end
    -- Neighbour agreement along x is close to independence (0.85^2 + 0.15^2 = 0.745).
    local same=0
    for x=0,N-2 do for z=0,N-1 do
        if (wear_of(x,z)~=nil)==(wear_of(x+1,z)~=nil) then same=same+1 end
    end end
    local agree=same/((N-1)*N)
    assert(math.abs(agree-0.745)<0.02, 'neighbour agreement '..agree)
    -- Only full blocks wear; slabs and stairs stay cobble for every column.
    for x=0,N-1,7 do for z=0,N-1,5 do
        assert(materials.skin_node(x,0,z,'slab',0)=='mcl_stairs:slab_cobble')
        local name,p2=materials.skin_node(x,0,z,'stair',3)
        assert(name=='mcl_stairs:stair_cobble' and p2==3)
    end end
    -- Stored shape params are passed through for full blocks too.
    local _,p2=materials.skin_node(4,0,4,'full',0); assert(p2==0)
    -- Fixed (preserved) nodes keep their name even when their column would wear.
    local fixed=assert(materials.skin({{x=0,y=0,z=0,name='mcl_stairs:slab_stonebrick',param2=0,fixed=true}}))
    assert(fixed[1].name=='mcl_stairs:slab_stonebrick')
    -- Negative coordinates are fine and not a mirror of the positive quadrant.
    assert(materials.wear_hash(-1,5)~=materials.wear_hash(1,5))
    assert(materials.is_road_full(materials.skin_node(-17,0,-42,'full',0)))
end

-- Biome families: VoxeLibre names map by pattern; unknown or missing is cobble.
do
    local want={Desert='smooth_red_sandstone', Desert_ocean='smooth_red_sandstone', Mesa='smooth_red_sandstone',
        MesaPlateauFM_grasstop='smooth_red_sandstone', MesaBryce='smooth_red_sandstone',
        Taiga='stone_brick', ColdTaiga='stone_brick', MegaSpruceTaiga='stone_brick', IcePlains='stone_brick',
        IcePlainsSpikes='stone_brick', Swampland='mud_brick', MangroveSwamp='mud_brick',
        Jungle='mossy_cobble', BambooJungleEdgeM='mossy_cobble',
        ColdTaiga_beach='stone_brick', Taiga_beach='stone_brick', Jungle_shore='mossy_cobble',
        MangroveSwamp_shore='mud_brick', Plains_beach='cobble', Plains='cobble', Forest='cobble', Savanna='cobble', ExtremeHills='cobble', MushroomIsland='cobble'}
    for name,id in pairs(want) do assert(materials.family_for_biome(name).id==id, name) end
    assert(materials.family_for_biome(nil)==materials.default and materials.family_for_biome(7)==materials.default)
end

-- Blend: t=0 is all a, t=1 all b, in between roughly proportional, deterministic,
-- and not the same pattern as wear.
do
    local a,b=materials.family('cobble'),materials.family('mud_brick')
    local n,hits=0,{[0.25]=0,[0.5]=0,[0.75]=0}
    for x=0,79 do for z=0,79 do
        n=n+1
        assert(materials.blend(a,b,0,x,z)==a and materials.blend(a,b,1,x,z)==b)
        assert(materials.blend(a,b,-1,x,z)==a and materials.blend(a,b,2,x,z)==b)
        for t in pairs(hits) do
            local r=materials.blend(a,b,t,x,z)
            assert(r==materials.blend(a,b,t,x,z) and (r==a or r==b))
            if r==b then hits[t]=hits[t]+1 end
        end
    end end
    for t,h in pairs(hits) do assert(math.abs(h/n-t)<0.03, 'blend share '..t..' got '..h/n) end
    local same=0
    for x=0,79 do for z=0,79 do
        if (materials.blend(a,b,0.15,x,z)==b)==(materials.wear_family(x,z)~=nil) then same=same+1 end
    end end
    -- Independent events at 0.15 each agree on about 0.85^2+0.15^2=0.745 of columns.
    assert(math.abs(same/n-0.745)<0.04, 'blend correlated with wear: '..same/n)
end

-- Skinning with an injected biome lookup: border at x=30 (desert west, jungle east).
do
    local calls=0
    local function biome_at(x,y,z) calls=calls+1; return x<30 and 'Desert' or 'Jungle' end
    local layout={}
    for x=0,59 do for z=0,2 do layout[#layout+1]={x=x,y=5,z=z,name=(x+z)%7==0 and 'mcl_stairs:slab_cobble' or 'mcl_core:cobble',param2=0} end end
    local out=assert(materials.skin(layout,biome_at))
    assert(#out==#layout and calls<=3*11*2, 'lookups bounded per cell, got '..calls)
    local again=assert(materials.skin(layout,biome_at))
    for i,q in ipairs(out) do assert(again[i].name==q.name and q.x==layout[i].x) end
    local function fam(q) return materials.family_of(q.name).id end
    local desert,jungle,mixed=0,0,0
    for _,q in ipairs(out) do
        if q.x<=21 then assert(fam(q)=='smooth_red_sandstone'); desert=desert+1
        elseif q.x>=38 then
            -- Jungle is two-tone: mossy or cobble, and cobble may wear to its usual mix.
            assert(fam(q)=='mossy_cobble' or fam(q)=='cobble' or fam(q)=='polished_andesite' or fam(q)=='stone_brick')
            jungle=jungle+1
        elseif fam(q)~=(q.x<30 and 'smooth_red_sandstone' or 'mossy_cobble') then mixed=mixed+1 end
        -- Slabs follow the family chosen for their column.
        if materials.kind_of(q.name)=='slab' then assert(q.name==materials.family(fam(q)).slab) end
    end
    assert(desert>0 and jungle>0 and mixed>0, 'border should mix both families')
    -- Order independence: a different route prefix/order gives the same family per column,
    -- even when the biome answer depends on y (so the first asker's y must not matter).
    do
        local function ybiome(x,y,z) return (x<30 and 'Desert' or 'Jungle') end
        local function yvary(x,y,z) return (x+ (y>=5 and 0 or 0) <30) and 'Desert' or 'Jungle' end
        local function tall(x,y,z) return y>=8 and 'Plains' or 'Swampland' end
        local cols={}
        for x=0,29 do cols[#cols+1]={x=x,y=(x%2==0) and 3 or 5,z=0,name='mcl_core:cobble',param2=0} end
        local rev={}
        for i=#cols,1,-1 do rev[#rev+1]=cols[i] end
        local sub={}
        for i=12,#cols do sub[#sub+1]=cols[i] end
        local full=assert(materials.skin(cols,tall))
        local back=assert(materials.skin(rev,tall))
        local part=assert(materials.skin(sub,tall))
        local byx={}
        for _,q in ipairs(full) do byx[q.x]=q.name end
        for _,q in ipairs(back) do assert(byx[q.x]==q.name,'reverse order differs at '..q.x) end
        for _,q in ipairs(part) do assert(byx[q.x]==q.name,'prefix differs at '..q.x) end
        -- Same cell, different y band: sampled at the band's middle, not the asker's y.
        local seen={}
        materials.skin({{x=0,y=8,z=0,name='mcl_core:cobble',param2=0},{x=1,y=15,z=0,name='mcl_core:cobble',param2=0}},
            function(x,y,z) seen[y]=true; return 'Plains' end)
        assert(seen[12] and not seen[8] and not seen[15])
    end
    -- No biome source: unchanged cobble behaviour, including wear.
    local plain=assert(materials.skin(layout))
    local ref=assert(materials.skin(layout,function() return 'Plains' end))
    for i,q in ipairs(plain) do assert(q.name==ref[i].name) end
    -- A lookup that errors or answers nil falls back to cobble.
    local bad=assert(materials.skin(layout,function() error('no biome') end))
    for i,q in ipairs(plain) do assert(q.name==bad[i].name) end
    -- Wear only replaces cobble: a mud-brick road never wears.
    local mud=assert(materials.skin(layout,function() return 'Swampland' end))
    for _,q in ipairs(mud) do assert(materials.family_of(q.name).id=='mud_brick') end
end

-- Two-tone jungle roads: outer lines of a 4-wide road are mostly mossy, inner lines
-- mostly cobble (wear lifts the cobble share a little, so inner is about 28%).
do
    local function jungle() return 'Jungle' end
    local function skinned(cols,biome)
        return assert(materials.skin(assert(shapes.layout(cols)),biome))
    end
    -- Mossy share of full blocks whose line(q) equals want.
    local function mossy_share(out,line,want)
        local m,n=0,0
        for _,q in ipairs(out) do
            if materials.kind_of(q.name)=='full' and line(q)==want then
                n=n+1
                if materials.family_of(q.name).id=='mossy_cobble' then m=m+1 end
            end
        end
        assert(n>0, 'no full blocks on line '..tostring(want))
        return m/n
    end
    local function outer(share) return share>=0.72 and share<=0.88 end
    local function inner(share) return share>=0.12 and share<=0.28 end
    local function by_z(q) return q.z end
    local function by_x(q) return q.x end
    local function by_diag(q) return q.x-q.z end

    -- Straight 4-wide road along X, then along Z.
    local cols={}
    for x=0,219 do for z=0,3 do cols[#cols+1]={x=x,y=0,z=z} end end
    local along_x=skinned(cols,jungle)
    assert(outer(mossy_share(along_x,by_z,0)) and inner(mossy_share(along_x,by_z,1))
        and inner(mossy_share(along_x,by_z,2)) and outer(mossy_share(along_x,by_z,3)))
    cols={}
    for z=0,219 do for x=0,3 do cols[#cols+1]={x=x,y=0,z=z} end end
    local along_z=skinned(cols,jungle)
    assert(outer(mossy_share(along_z,by_x,0)) and inner(mossy_share(along_z,by_x,1))
        and inner(mossy_share(along_z,by_x,2)) and outer(mossy_share(along_z,by_x,3)))

    -- Diagonal 4-wide road built from raster segments; lines of constant x-z run along it.
    local seen,dcols={},{}
    for i=0,59 do
        local seg=assert(raster.segment({x=4*i,y=0,z=4*i},{x=4*i+4,y=0,z=4*i+4}))
        for _,p in ipairs(seg.columns) do
            local k=p.x..':'..p.z
            if not seen[k] then seen[k]=true; dcols[#dcols+1]={x=p.x,y=0,z=p.z} end
        end
    end
    local diag=skinned(dcols,jungle)
    assert(outer(mossy_share(diag,by_diag,-1)) and outer(mossy_share(diag,by_diag,2)))
    assert(inner(mossy_share(diag,by_diag,0)) and inner(mossy_share(diag,by_diag,1)))

    -- Segment ends are not edges: the inner columns at each end stay mostly cobble.
    -- Each road sits at its own offset so the hash is sampled afresh.
    local end_m,end_n=0,0
    for k=0,19 do
        local x0=k*1000
        cols={}
        for x=x0,x0+199 do for z=0,3 do cols[#cols+1]={x=x,y=0,z=z} end end
        for _,q in ipairs(skinned(cols,jungle)) do
            if (q.x==x0 or q.x==x0+199) and (q.z==1 or q.z==2) then
                end_n=end_n+1
                if materials.family_of(q.name).id=='mossy_cobble' then end_m=end_m+1 end
            end
        end
    end
    assert(end_n==80 and end_m/end_n<0.45, 'segment end inner mossy share '..end_m/end_n)

    -- Deterministic: the same layout skins to the same names; a fresh pass agrees.
    local again=skinned(dcols,jungle)
    for i,q in ipairs(diag) do assert(again[i].name==q.name and again[i].param2==q.param2) end

    -- Slabs follow their column's pick: a full block and a slab share (x, z).
    local pair={}
    for x=0,59 do for z=0,3 do
        pair[#pair+1]={x=x,y=0,z=z,name='mcl_core:cobble',param2=0}
        pair[#pair+1]={x=x,y=1,z=z,name='mcl_stairs:slab_cobble',param2=0}
    end end
    local both=assert(materials.skin(pair,jungle))
    for i=1,#pair,2 do
        local f,s=both[i],both[i+1]
        -- Slabs never wear, so a worn full block still sits beside a cobble or mossy slab.
        assert(s.name=='mcl_stairs:slab_cobble' or s.name=='mcl_stairs:slab_mossycobble')
        assert(f.name=='mcl_core:cobble' or materials.family_of(f.name).id=='mossy_cobble'
            or materials.family_of(f.name).id=='polished_andesite' or materials.family_of(f.name).id=='stone_brick')
    end

    -- Other biomes are unchanged: desert stays smooth sandstone, and a plains road
    -- matches a road skinned with no biome at all.
    cols={}
    for x=0,59 do for z=0,3 do cols[#cols+1]={x=x,y=0,z=z} end end
    local layout=assert(shapes.layout(cols))
    for _,q in ipairs(assert(materials.skin(layout,function() return 'Desert' end))) do
        assert(materials.family_of(q.name).id=='smooth_red_sandstone')
    end
    local plain=assert(materials.skin(layout))
    for i,q in ipairs(assert(materials.skin(layout,function() return 'Plains' end))) do
        assert(q.name==plain[i].name)
    end
end

print('ok - road materials')
