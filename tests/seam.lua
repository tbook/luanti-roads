-- SPDX-License-Identifier: GPL-3.0-or-later
local seam=dofile('src/seam.lua')
local surface=dofile('src/surface.lua')
local source_classify=surface.classify
local p={x=1,y=2,z=3,name='mcl_core:cobble',param2=7,has_metadata=false,protected=false}
local node={name=p.name,param2=p.param2}
local metadata,protection,timer=false,false,false
local access={get_node=function() return node end,has_metadata=function() return metadata end,
    is_protected=function() return protection end}
local function check(patch)
    return seam.check_patch(patch or {p},access,'alice',function() return timer end)
end
assert(check())
for _,v in ipairs({true,'unknown'}) do
    metadata=v; local ok,err=check(); assert(not ok and err.code=='seam_changed'); metadata=false
    protection=v; ok,err=check(); assert(not ok and err.code=='seam_changed'); protection=false
    timer=v; ok,err=check(); assert(not ok and err.code=='seam_changed'); timer=false
end
node={name=p.name,param2=8}; local ok,err=check(); assert(not ok and err.code=='seam_changed')
node={name='ignore',param2=7}; ok,err=check(); assert(not ok and err.code=='seam_unavailable')
node=nil; ok,err=check(); assert(not ok and err.code=='seam_unavailable')
node={name=p.name,param2=p.param2}
assert(not check({p,p}))
local oversized={}; for i=1,513 do oversized[i]=p end
assert(not check(oversized))
local maximum={}
for i=1,512 do maximum[i]={x=i,y=2,z=3,name=p.name,param2=p.param2,has_metadata=false,protected=false} end
assert(check(maximum))
local holes={[1]=p,[3]=p}; assert(not check(holes))
access.get_node=function() error('unloaded') end
assert(not check())
print('ok - exact seam patch inspection')

local raster=dofile('src/raster.lua')
local a,b,c={x=0,y=0,z=0},{x=4,y=0,z=0},{x=8,y=0,z=0}
local columns=assert(raster.join(assert(raster.segment(a,b)),assert(raster.segment(b,c)))).columns
local plan={centerline={a,b,c},headings={0,0},expectations={},writes={}}
local snapshot={}
for _,column in ipairs(columns) do
    for y=-1,3 do
        local pos={x=column.x,y=y,z=column.z}
        plan.expectations[#plan.expectations+1]={x=pos.x,y=y,z=pos.z,kind=y<=0 and 'natural' or 'air',material=y<=0 and 'mcl_core:stone' or nil,protected=false}
        snapshot[#snapshot+1]={x=pos.x,y=y,z=pos.z,name=y<=0 and 'mcl_core:stone' or 'air',
            param2=7,has_metadata=false,protected=false,has_timer=false}
        if y==0 then plan.writes[#plan.writes+1]={x=pos.x,y=y,z=pos.z,kind='road'} end
    end
end
local derived=assert(seam.derive(raster,plan,columns,snapshot,source_classify))
assert(seam.validate(raster,derived))
assert(#derived.tail==3 and #derived.surfaces==#columns and #derived.preserved==#columns*5)
for _,v in ipairs(derived.preserved) do
    if v.y==0 then assert(v.name=='mcl_core:cobble' and v.param2==0)
    else assert(v.param2==7) end
end
local removed=table.remove(derived.preserved)
assert(not seam.validate(raster,derived))
derived.preserved[#derived.preserved+1]=removed
assert(seam.validate(raster,derived))
local old=snapshot[1].has_timer; snapshot[1].has_timer=true
assert(not seam.derive(raster,plan,columns,snapshot,source_classify)); snapshot[1].has_timer=old
local name=snapshot[1].name; snapshot[1].name='mcl_core:dirt'
assert(not seam.derive(raster,plan,columns,snapshot,source_classify)); snapshot[1].name=name
plan.headings[2]=1; assert(not seam.derive(raster,plan,columns,snapshot,source_classify)); plan.headings[2]=0
-- Allowlisted shaped road writes are recorded as written; anything else is rejected.
local road=plan.writes[1]
assert(road.kind=='road' and road.y==0)
local function recorded(d)
    for _,v in ipairs(d.preserved) do if v.x==road.x and v.y==0 and v.z==road.z then return v end end
end
for _,shape in ipairs({{'mcl_stairs:stair_cobble',3},{'mcl_stairs:slab_cobble',0},{'mcl_stairs:stair_cobble',0},
    {'mcl_core:cobble',0}}) do
    road.name=shape[1]; road.param2=shape[2]
    local d=assert(seam.derive(raster,plan,columns,snapshot,source_classify))
    local found=recorded(d)
    assert(found.name==shape[1] and found.param2==shape[2])
    assert(seam.validate(raster,d))
end
-- Any road family's full, slab and stair nodes are accepted as seam road nodes.
for _,shape in ipairs({{'mcl_core:stonebrick',0},{'mcl_stairs:stair_stonebrick',2},{'mcl_stairs:slab_mud_brick',0}}) do
    road.name=shape[1]; road.param2=shape[2]
    local d=assert(seam.derive(raster,plan,columns,snapshot,source_classify))
    local found=recorded(d)
    assert(found.name==shape[1] and found.param2==shape[2])
    assert(seam.validate(raster,d))
end
for _,shape in ipairs({{'mcl_stairs:stair_cobble',4},{'mcl_stairs:slab_cobble_top',0},{'mcl_stairs:slab_cobble',1},
    {'mcl_core:cobble',1},{'mcl_core:stone',0},{nil,2}}) do
    road.name=shape[1]; road.param2=shape[2]
    local rejected,why=seam.derive(raster,plan,columns,snapshot,source_classify)
    assert(not rejected and why.code=='seam_changed')
end
road.name=nil; road.param2=nil
local plain=assert(seam.derive(raster,plan,columns,snapshot,source_classify))
assert(recorded(plain).name=='mcl_core:cobble' and recorded(plain).param2==0)
-- validate rejects a non-road node at a surface y.
recorded(plain).name='mcl_core:stone'
local bad,why=seam.validate(raster,plain)
assert(not bad and why.code=='seam_changed')
recorded(plain).name='mcl_core:cobble'
assert(seam.validate(raster,plain))
print('ok - shaped road writes recorded inside seam tail')
local first=columns[1]
for y=-510,-2 do
    plan.expectations[#plan.expectations+1]={x=first.x,y=y,z=first.z,kind='natural',material='mcl_core:stone',protected=false}
    snapshot[#snapshot+1]={x=first.x,y=y,z=first.z,name='mcl_core:stone',param2=0,
        has_metadata=false,protected=false,has_timer=false}
end
local oversized,limit=seam.derive(raster,plan,columns,snapshot,source_classify)
assert(not oversized and limit.limit==512 and limit.observed==513)
for y=-510,-2 do table.remove(plan.expectations); table.remove(snapshot) end
local first_node=table.remove(snapshot,1); assert(not seam.derive(raster,plan,columns,snapshot,source_classify))
table.insert(snapshot,1,first_node)
print('ok - derive exact source seam')

-- Seasons swaps of a preserved seam node compare equal in both directions;
-- a different node still fails, and the grass decay tolerance still applies.
seam.set_canonical_name(dofile('src/surface.lua').canonical)
local winter={name='seasons:dirt_with_grass_winter',param2=0}
local summer={name='mcl_core:dirt_with_grass',param2=0}
assert(seam.matches_node(winter,summer) and seam.matches_node(summer,winter))
assert(seam.matches_node(winter,{name='seasons:dirt_with_grass_spring',param2=0}))
assert(not seam.matches_node(winter,{name='mcl_core:stone',param2=0}))
assert(not seam.matches_node(winter,{name='mcl_core:dirt_with_grass',param2=1}))
local seasonal_p={x=1,y=2,z=3,name='seasons:oak_leaves_winter',param2=0,has_metadata=false,protected=false}
local function seasonal_patch(world)
    local access={get_node=function() return world end,has_metadata=function() return false end,
        is_protected=function() return false end}
    return seam.check_patch({seasonal_p},access,'alice',function() return false end)
end
assert(seasonal_patch({name='mcl_core:leaves',param2=0}))
assert(seasonal_patch({name='seasons:oak_leaves_fall_red',param2=0}))
local rejected,why=seasonal_patch({name='mcl_core:birchleaves',param2=0})
assert(not rejected and why.code=='seam_changed')
-- Dirt decay under a seasonal grass seam node keeps its cobble-cap tolerance.
local decay_p={x=1,y=2,z=3,name='seasons:dirt_with_grass_winter',param2=0}
local index={['1:3:3']={name='mcl_core:cobble',param2=0}}
assert(seam.matches_node(decay_p,{name='mcl_core:dirt',param2=0},index))
assert(not seam.matches_node(decay_p,{name='mcl_core:dirt',param2=0},nil))
print('ok - seasonal names compare as their base nodes on the seam')
-- check_request: surface.inspect reports a real shaped road over natural ground
-- as structure. Only the exact, sole road blocker may be continued.
do
    seam.set_classify(source_classify)
    local function request(patch)
        return {provenance={start={origin='growth_seam'}},start_seam=patch,start_heading=patch.heading,
            start=patch.endpoint}
    end
    local function setup(name,param2,extra_obstruction,options)
        local patch=assert(seam.derive(raster,plan,columns,snapshot,source_classify))
        local nodes={}
        for _,v in ipairs(patch.preserved) do
            if v.y==0 then v.name=name; v.param2=param2 end
            local actual_name=v.name
            if options and options.grass_decay and v.y==-1 then
                v.name='mcl_core:dirt_with_grass'; v.param2=0; actual_name='mcl_core:dirt'
            end
            nodes[v.x..':'..v.y..':'..v.z]={name=actual_name,param2=v.param2}
        end
        for _,p in ipairs(patch.surfaces) do
            if extra_obstruction then nodes[p.x..':4:'..p.z]={name='mcl_core:glass',param2=0} end
            if options and options.unknown then nodes[p.x..':-8:'..p.z]={name='ignore',param2=0} end
        end
        local acc={get_node=function(p) return nodes[p.x..':'..p.y..':'..p.z]
                or {name='air',param2=0} end,
            has_metadata=function() return false end,is_protected=function() return false end,
            get_natural_light=function() return options and options.light or 15 end}
        local terrain=assert(surface.inspect({min_x=-2,max_x=12,min_y=options and options.min_y or -10,max_y=10,
            min_z=-2,max_z=2},'alice',acc))
        terrain.owner='alice'
        return patch,acc,terrain
    end
    local patch,acc,terrain=setup('mcl_stairs:slab_cobble',0)
    assert(terrain.get_column(patch.surfaces[1].x,patch.surfaces[1].z).status=='structure')
    local ok,err,overlay=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(ok,err and err.reason)
    local col=overlay.get_column(patch.surfaces[1].x,patch.surfaces[1].z)
    assert(col.status=='ok' and col.ground_y==0 and col.material=='mcl_stairs:slab_cobble')
    assert(col.band[0].kind=='natural' and col.band[0].material=='mcl_stairs:slab_cobble' and col.band[0].protected==false)
    assert(col.band[1].kind=='air' and col.band[3].kind=='air' and col.band[-1].material=='mcl_core:stone')
    patch,acc,terrain=setup('mcl_stairs:stair_cobble',3)
    ok,err,overlay=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(ok,err and err.reason)
    col=overlay.get_column(patch.surfaces[1].x,patch.surfaces[1].z)
    assert(col.material=='mcl_stairs:stair_cobble')
    patch,acc,terrain=setup('mcl_stairs:slab_cobble',0,false,{grass_decay=true})
    ok,err,overlay=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(ok,err and err.reason)
    patch,acc,terrain=setup('mcl_core:stone',0)
    ok,err=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(not ok and err.code=='seam_changed')
    patch,acc,terrain=setup('mcl_stairs:slab_cobble_top',0)
    ok,err=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(not ok and err.code=='seam_changed')
    patch,acc,terrain=setup('mcl_core:cobble',0,true)
    ok,err=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(not ok and err.code=='seam_changed')
    patch,acc,terrain=setup('mcl_stairs:slab_cobble',0,true)
    ok,err=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(not ok and err.code=='seam_changed')
    patch,acc,terrain=setup('mcl_stairs:slab_cobble',0,false,{light=14})
    ok,err=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(not ok and err.code=='seam_changed')
    patch,acc,terrain=setup('mcl_stairs:slab_cobble',0,false,{unknown=true})
    ok,err=seam.check_request(raster,request(patch),terrain,acc,function() return false end)
    assert(not ok and err.code=='seam_changed')
end
print('ok - seam request overlays an exact shaped surface')

do
    local function attach(a,connector)
        return seam.check_goal_attachment({goal_attachment=a,provenance={goal={connector=connector}}})
    end
    local ok,err,set=attach({version=1,kind='bridge',headings={2}})
    assert(ok and err==nil and set[2] and not set[0])
    assert(select(3,attach(nil))==nil)
    for _,bad in ipairs({{version=1,kind='bridge',headings={0,2}},{version=1,kind='bridge',headings={1}},
        {version=1,kind='bridge',headings={}},{version=2,kind='bridge',headings={0}},
        {version=1,headings={0}},{version=1,kind='bridge',headings={8}}}) do
        ok,err=attach(bad); assert(not ok and err.code=='seam_changed')
    end
    -- With a connector the existing published-exit rule still applies (compose rejects it for bridges).
    ok,err=attach({version=1,kind='bridge',headings={0}},{origin='published_exit'}); assert(ok)
    ok,err=attach({version=1,kind='bridge',headings={0}},{origin='other'}); assert(not ok)
    -- Village attachments are unchanged.
    ok,_,set=attach({version=1,kind='village',headings={0,1,2}}); assert(ok and set[1])
end
print('ok - bridge goal attachment')
