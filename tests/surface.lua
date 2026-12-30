local surface = dofile("src/surface.lua")
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error(name .. ": " .. tostring(err)) end
    count = count + 1
end
local bounds = {min_x=-1,max_x=15,min_y=-6,max_y=8,min_z=0,max_z=0}
local overrides, metadata, protection, reads, light = {}, {}, {}, 0, {}
local function key(p) return p.x .. ":" .. p.y .. ":" .. p.z end
local access = {
    get_node = function(p)
        reads = reads + 1
        assert(p.x >= bounds.min_x and p.x <= bounds.max_x and p.y >= bounds.min_y and p.y <= bounds.max_y)
        local name = overrides[key(p)]
        if name == "unloaded" then return nil end
        return {name=name or (p.y <= 0 and "mcl_core:stone" or "air")}
    end,
    has_metadata = function(p) return metadata[key(p)] or false end,
    is_protected = function(p, owner) assert(owner == "alice"); return protection[key(p)] or false end,
    get_natural_light = function(p, time)
        assert(time == 0.5 and p.y == bounds.max_y)
        local value=light[p.x]
        if value == "error" then error("light unavailable") end
        if value == "nil" then return nil end
        return value or 15
    end,
}
local function reset() overrides, metadata, protection, reads, light = {}, {}, {}, 0, {} end
local function snap() return assert(surface.inspect(bounds,"alice",access)) end
local function set(x,y,name) overrides[x .. ":" .. y .. ":0"] = name end
test("full bounded scan, band, protection and stable snapshot", function()
    reset(); protection["1:2:0"] = true
    local s = snap(); assert(reads == 17*15)
    local c=s.get_column(1,0); assert(c.status == "ok" and c.ground_y == 0)
    assert(c.band[-3].kind == "natural" and c.band[5].kind == "air" and c.band[2].protected)
    set(1,1,"mcl_core:water_source"); assert(s.get_column(1,0).status == "ok")
    assert(s.get_column(16,0).status == "outside")
end)
test("canopy and obstruction in excavation band", function()
    reset(); set(1,4,"mcl_core:leaves"); set(1,-1,"mcl_core:glass")
    local c=snap().get_column(1,0)
    assert(c.status == "ok" and c.band[4].kind == "replaceable" and c.band[-1].kind == "obstacle")
end)
test("water, roof, metadata, unknown and unloaded", function()
    reset(); set(0,1,"mcl_core:water_source"); set(1,4,"mcl_core:glass")
    set(2,2,"ignore"); set(3,-4,"unloaded"); metadata["4:0:0"]=true
    local s=snap()
    assert(s.get_column(0,0).status == "water")
    assert(s.get_column(1,0).status == "structure")
    assert(s.get_column(2,0).status == "unknown" and s.get_column(3,0).status == "unknown")
    assert(s.get_column(4,0).status == "structure")
end)
test("clipped scan and headroom", function()
    reset(); for y=1,8 do set(0,y,"mcl_core:stone") end
    for y=-3,0 do set(1,y,"air") end
    set(2,3,"mcl_flowers:tallgrass")
    local s=snap(); assert(s.get_column(0,0).status == "unknown")
    assert(s.get_column(1,0).status == "unknown")
    assert(s.get_column(2,0).band[3].kind == "replaceable")
end)
test("endpoint checks requested and snapped independently", function()
    reset(); local s=snap()
    local p=assert(surface.endpoints(s,{x=0,y=0.5,z=0},{x=5,y=0.5,z=0}))
    assert(p.goal.ground.x == 5 and p.goal.resolved.x == 4)
    assert(not surface.endpoints(s,{x=0,y=3,z=0},{x=5,y=.5,z=0}))
    assert(not surface.endpoints(s,{x=0,y=-2,z=0},{x=5,y=.5,z=0}))
    assert(not surface.endpoints(s,{x=0,y=.5,z=0},{x=1,y=.5,z=0}))
    set(4,1,"mcl_core:water_source"); s=snap()
    assert(not surface.endpoints(s,{x=0,y=.5,z=0},{x=5,y=.5,z=0}))
end)
test("player feet from collision box", function()
    local p={get_pos=function() return {x=1,y=4,z=2} end,
        get_properties=function() return {collisionbox={-0.3,-1,-0.3,0.3,0.8,0.3}} end}
    assert(surface.player_feet(p).y == 3)
end)
test("nonwalkable grass permits endpoints; walkable leaves reject them", function()
    reset(); set(0,1,"mcl_flowers:tallgrass")
    local s=snap()
    assert(surface.endpoints(s,{x=0,y=.5,z=0},{x=5,y=.5,z=0}))
    set(0,1,"mcl_core:leaves"); s=snap()
    assert(not surface.endpoints(s,{x=0,y=.5,z=0},{x=5,y=.5,z=0}))
end)
test("ordinary flowers allow routing but retain metadata and protection", function()
    reset(); set(0,1,"mcl_flowers:poppy"); set(1,1,"mcl_flowers:dandelion")
    set(2,1,"mcl_flowers:tulip_red"); protection["0:1:0"]=true; metadata["1:1:0"]=true
    local s=snap(); local poppy=s.get_column(0,0)
    assert(poppy.status=="ok" and poppy.band[1].kind=="replaceable" and poppy.band[1].protected)
    assert(s.get_column(1,0).status=="structure")
    assert(s.get_column(2,0).band[1].kind=="replaceable")
    assert(surface.endpoints(s,{x=0,y=.5,z=0},{x=5,y=.5,z=0}))
    assert(surface.classify({name="mcl_core:tree"},false).kind=="replaceable")
    assert(surface.classify({name="mcl_flowerpots:flower_pot"},false).kind=="obstacle")
end)
test("both double fern halves are replaceable while metadata remains an obstacle", function()
    for _,name in ipairs({"mcl_flowers:double_fern", "mcl_flowers:double_fern_top"}) do
        assert(surface.classify({name=name},false).kind=="replaceable",name)
        assert(surface.classify({name=name},true).kind=="obstacle",name)
    end
    reset(); set(0,1,"mcl_flowers:double_fern"); set(0,2,"mcl_flowers:double_fern_top")
    protection["0:1:0"]=true
    local col=snap().get_column(0,0)
    assert(col.status=="ok" and col.band[1].kind=="replaceable" and col.band[2].kind=="replaceable")
    assert(col.band[1].protected and not col.band[2].protected)
end)
test("thin snow permits endpoint selection while retaining metadata and protection", function()
    reset(); set(0,0,"mcl_core:dirt_with_grass_snow"); set(0,1,"mcl_core:snow")
    set(1,1,"mcl_core:snow"); metadata["1:1:0"]=true
    set(2,1,"mcl_core:snow"); protection["2:1:0"]=true
    set(3,1,"mcl_core:snow_2")
    local s=snap()
    assert(s.get_column(0,0).status=="ok" and s.get_column(0,0).band[1].kind=="replaceable")
    assert(surface.endpoints(s,{x=0,y=.5,z=0},{x=5,y=.5,z=0}))
    assert(s.get_column(1,0).status=="structure")
    assert(s.get_column(2,0).band[1].protected)
    assert(s.get_column(3,0).status=="structure")
end)
test("natural decorations and exposed ores retain their protections", function()
    reset(); set(0,1,"mcl_core:vine"); set(1,1,"mcl_mushrooms:mushroom_brown")
    set(2,1,"mcl_mushrooms:mushroom_red"); set(3,0,"mcl_core:stone_with_coal")
    set(4,0,"mcl_copper:stone_with_copper"); metadata["1:1:0"]=true; protection["3:0:0"]=true
    local s=snap()
    assert(s.get_column(0,0).band[1].kind=="replaceable")
    assert(s.get_column(1,0).status=="structure" and s.get_column(2,0).band[1].kind=="replaceable")
    assert(s.get_column(3,0).material=="mcl_core:stone_with_coal" and s.get_column(3,0).band[0].protected)
    assert(s.get_column(4,0).material=="mcl_copper:stone_with_copper")
    assert(surface.classify({name="mcl_core:stone_with_coal"},true).kind=="obstacle")
    assert(surface.classify({name="mcl_farming:wheat_8"},false).kind=="obstacle")
end)
test("explicit classification and engine read adapter", function()
    assert(surface.classify({name="other:stone"},false).kind == "obstacle")
    assert(surface.classify({name="mcl_core:stone"},true).kind == "obstacle")
    local engine={get_node_or_nil=function() return {name="air"} end,
        get_meta=function() return {to_table=function() return {fields={},inventory={}} end} end,
        is_protected=function() return false end,
        get_natural_light=function(_, time) assert(time == .5); return 0 end,
        get_node_light=function() return 15 end}
    local a=surface.engine_access(engine); assert(a.has_metadata({}) == false)
    assert(a.get_natural_light({}, .5) == 0)
end)
test("noon natural daylight distinguishes open sky from dark or unavailable", function()
    reset(); set(1,4,"mcl_core:leaves")
    light[2]=0; light[3]=14; light[4]="nil"; light[5]="error"
    set(6,8,"mcl_core:leaves")
    local s=snap()
    assert(s.get_column(0,0).status == "ok" and s.get_column(1,0).status == "ok")
    for x=2,6 do assert(s.get_column(x,0).status == "unknown") end
end)
test("VoxeLibre biome surface materials are natural and retain identity", function()
    reset()
    local materials={"mcl_core:dirt_with_grass_snow", "mcl_core:podzol", "mcl_core:redsand",
        "mcl_core:coarse_dirt", "mcl_core:grass_path", "mcl_core:mycelium", "mcl_mud:mud",
        "mcl_colorblocks:hardened_clay", "mcl_colorblocks:hardened_clay_red",
        "mcl_colorblocks:hardened_clay_orange", "mcl_colorblocks:hardened_clay_yellow",
        "mcl_colorblocks:hardened_clay_brown", "mcl_colorblocks:hardened_clay_white",
        "mcl_colorblocks:hardened_clay_silver"}
    for x, name in ipairs(materials) do
        set(x,0,name)
        set(x,-1,name) -- generated surface material is also valid filler
    end
    local s=snap()
    for x, name in ipairs(materials) do
        local col=s.get_column(x,0)
        assert(col.status == "ok" and col.ground_y == 0 and col.material == name)
        assert(col.fill_material == (name == "mcl_core:grass_path" and "mcl_core:dirt" or name))
        assert(col.band[0].kind == "natural" and col.band[0].material == name)
        assert(col.band[-1].kind == "natural" and col.band[-1].material == name)
        assert(surface.classify({name=name},true).kind == "obstacle")
    end
    for _,name in ipairs({"mcl_colorblocks:hardened_clay_blue", "mcl_core:wood",
        "mcl_mud:packed_mud", "other:coarse_dirt"}) do
        assert(surface.classify({name=name},false).kind=="obstacle",name)
    end
end)
test("seasons grass, tall grass, leaves and dormant flowers classify as the nodes they replace", function()
    local same = {
        {"seasons:dirt_with_grass_spring", "natural", "mcl_core:dirt_with_grass"},
        {"seasons:dirt_with_grass_winter", "natural", "mcl_core:dirt_with_grass"},
        {"seasons:tallgrass_spring", "replaceable", "mcl_flowers:tallgrass"},
        {"seasons:tallgrass_winter", "replaceable", "mcl_flowers:tallgrass"},
        {"seasons:oak_leaves_spring", "replaceable", "mcl_core:leaves"},
        {"seasons:oak_leaves_fall_red", "replaceable", "mcl_core:leaves"},
        {"seasons:oak_leaves_fall_yellow", "replaceable", "mcl_core:leaves"},
        {"seasons:oak_leaves_winter", "replaceable", "mcl_core:leaves"},
        {"seasons:oak_leaves_winter_orphan", "replaceable", "mcl_core:leaves_orphan"},
        {"seasons:dark_oak_leaves_winter", "replaceable", "mcl_core:darkleaves"},
        {"seasons:dark_oak_leaves_fall_red_orphan", "replaceable", "mcl_core:darkleaves_orphan"},
        {"seasons:birch_leaves_fall", "replaceable", "mcl_core:birchleaves"},
        {"seasons:birch_leaves_winter_orphan", "replaceable", "mcl_core:birchleaves_orphan"},
        {"seasons:spruce_leaves_winter", "replaceable", "mcl_core:spruceleaves"},
        {"seasons:mcl_flowers_poppy_dormant", "replaceable", "mcl_flowers:poppy"},
        {"seasons:mcl_flowers_fern_dormant", "replaceable", "mcl_flowers:fern"},
    }
    for _, c in ipairs(same) do
        local entry = surface.classify({name=c[1]}, false)
        assert(entry.kind == c[2] and entry.material == c[3], c[1])
        assert(surface.classify({name=c[1]}, true).kind == "obstacle", c[1] .. " with metadata")
    end
end)
test("sweet berry stages classify as one replaceable plant", function()
    for stage = 0, 3 do
        local name = "mcl_farming:sweet_berry_bush_" .. stage
        local entry = surface.classify({name=name}, false)
        assert(entry.kind == "replaceable" and entry.material == "mcl_farming:sweet_berry_bush_0", name)
        assert(surface.classify({name=name}, true).kind == "obstacle", name .. " with metadata")
    end
    assert(surface.classify({name="mcl_farming:sweet_berry_bush_4"}, false).kind == "obstacle")
end)
test("unlisted seasonal and excluded plants stay obstacles", function()
    for _, name in ipairs({"seasons:dirt_with_grass_summer", "seasons:mcl_flowers_wither_rose_dormant",
        "mcl_flowers:sunflower", "mcl_flowers:waterlily", "mcl_core:birchsapling"}) do
        assert(surface.classify({name=name}, false).kind == "obstacle", name)
    end
end)
test("seasonal and berry variants plan like their base nodes and keep metadata and protection", function()
    reset(); set(0,0,"seasons:dirt_with_grass_winter"); set(0,1,"seasons:tallgrass_winter")
    set(1,1,"mcl_farming:sweet_berry_bush_3"); set(2,1,"seasons:mcl_flowers_poppy_dormant")
    set(3,1,"seasons:tallgrass_spring"); metadata["3:1:0"]=true
    set(4,1,"mcl_farming:sweet_berry_bush_1"); protection["4:1:0"]=true
    local s = snap()
    local grass = s.get_column(0,0)
    assert(grass.status == "ok" and grass.material == "mcl_core:dirt_with_grass")
    assert(grass.fill_material == "mcl_core:dirt_with_grass" and grass.band[0].kind == "natural")
    assert(grass.band[1].kind == "replaceable" and grass.band[1].material == "mcl_flowers:tallgrass")
    assert(s.get_column(1,0).band[1].material == "mcl_farming:sweet_berry_bush_0")
    assert(s.get_column(2,0).band[1].material == "mcl_flowers:poppy")
    assert(s.get_column(3,0).status == "structure")
    local guarded = s.get_column(4,0)
    assert(guarded.status == "ok" and guarded.band[1].kind == "replaceable" and guarded.band[1].protected)
    assert(surface.endpoints(s, {x=0,y=.5,z=0}, {x=5,y=.5,z=0}))
end)
test("double grass and Seasons variants classify as the paired plant", function()
    local same = {
        {"mcl_flowers:double_grass", "mcl_flowers:double_grass"},
        {"mcl_flowers:double_grass_top", "mcl_flowers:double_grass_top"},
        {"seasons:double_grass_spring", "mcl_flowers:double_grass"},
        {"seasons:double_grass_winter", "mcl_flowers:double_grass"},
        {"seasons:double_grass_top_spring", "mcl_flowers:double_grass_top"},
        {"seasons:double_grass_top_winter", "mcl_flowers:double_grass_top"},
    }
    for _, c in ipairs(same) do
        local entry = surface.classify({name=c[1]}, false)
        assert(entry.kind == "replaceable" and entry.material == c[2], c[1])
        assert(surface.classify({name=c[1]}, true).kind == "obstacle", c[1] .. " with metadata")
    end
    reset(); set(0,1,"seasons:double_grass_winter"); set(0,2,"seasons:double_grass_top_winter")
    protection["0:1:0"] = true
    local col = snap().get_column(0,0)
    assert(col.status == "ok" and col.band[1].material == "mcl_flowers:double_grass")
    assert(col.band[2].material == "mcl_flowers:double_grass_top" and col.band[1].protected)
    reset(); set(0,1,"mcl_flowers:double_grass"); metadata["0:2:0"] = true
    set(0,2,"mcl_flowers:double_grass_top")
    assert(snap().get_column(0,0).status == "structure")
end)
-- Seeded targets (#242): leaves and trunks above a target do not reject it;
-- water, structures and unknown ground still do. The player path keeps the rule.
reset()
set(1,1,"mcl_core:tree"); set(1,2,"mcl_core:tree")
set(2,1,"mcl_core:tree"); set(2,2,"mcl_core:leaves"); set(2,3,"mcl_core:leaves"); set(2,4,"mcl_core:leaves")
set(5,1,"mcl_core:leaves")
set(6,1,"mcl_core:water_source")
set(7,2,"mcl_core:glass")
set(8,2,"ignore")
test("seeded ground accepts leaves and trunks, player ground keeps the rule", function()
    local s=snap()
    for _,x in ipairs({1,2,5}) do
        local feet={x=x,y=.5,z=0}
        assert(surface.ground(s,feet)==nil and surface.ground(s,feet,true)~=nil, "column "..x)
    end
    -- Endpoints: the goal is seeded only when asked; the start is never seeded.
    assert(surface.endpoints(s,{x=0,y=.5,z=0},{x=5,y=.5,z=0})==nil)
    assert(surface.endpoints(s,{x=0,y=.5,z=0},{x=5,y=.5,z=0},true)~=nil)
    assert(surface.endpoints(s,{x=5,y=.5,z=0},{x=0,y=.5,z=0},true)==nil)
end)
test("seeded ground still rejects water, structures and unknown ground", function()
    local s=snap()
    assert(s.get_column(6,0).status=="water" and surface.ground(s,{x=6,y=.5,z=0},true)==nil)
    assert(s.get_column(7,0).status=="structure" and surface.ground(s,{x=7,y=.5,z=0},true)==nil)
    assert(s.get_column(8,0).status=="unknown" and surface.ground(s,{x=8,y=.5,z=0},true)==nil)
    assert(surface.endpoints(s,{x=0,y=.5,z=0},{x=6,y=.5,z=0},true)==nil)
    assert(surface.endpoints(s,{x=0,y=.5,z=0},{x=8,y=.5,z=0},true)==nil)
end)
test("mangrove roots: plain roots are trunk-like replaceable nodes, muddy roots natural, waterlogged roots obstacles", function()
    local roots = surface.classify({name="mcl_mangrove:mangrove_roots", param2=1}, false)
    assert(roots.kind == "replaceable" and roots.material == "mcl_mangrove:mangrove_roots" and roots.node_param2 == 1)
    assert(surface.classify({name="mcl_mangrove:mangrove_roots"}, true).kind == "obstacle")
    assert(surface.trunk_nodes["mcl_mangrove:mangrove_roots"])
    local muddy = surface.classify({name="mcl_mangrove:mangrove_mud_roots"}, false)
    assert(muddy.kind == "natural" and muddy.material == "mcl_mangrove:mangrove_mud_roots")
    assert(not surface.trunk_nodes["mcl_mangrove:mangrove_mud_roots"])
    for _, name in ipairs({"mcl_mangrove:water_logged_roots", "mcl_mangrove:river_water_logged_roots"}) do
        assert(surface.classify({name=name, param2=0}, false).kind == "obstacle", name)
        assert(not surface.trunk_nodes[name], name)
    end
end)
test("bamboo stalks are trunk-like replaceable nodes, crafted bamboo stays an obstacle", function()
    for _, name in ipairs({"mcl_bamboo:bamboo", "mcl_bamboo:bamboo_1", "mcl_bamboo:bamboo_2",
        "mcl_bamboo:bamboo_3", "mcl_bamboo:bamboo_endcap"}) do
        local stalk = surface.classify({name=name, param2=0}, false)
        assert(stalk.kind == "replaceable" and stalk.material == name and stalk.node_param2 == 0, name)
        assert(surface.trunk_nodes[name], name)
        assert(surface.classify({name=name}, true).kind == "obstacle", name)
    end
    for _, name in ipairs({"mcl_bamboo:bamboo_block", "mcl_bamboo:bamboo_plank", "mcl_bamboo:bamboo_mosaic",
        "mcl_bamboo:bamboo_block_stripped", "mcl_bamboo:scaffolding"}) do
        assert(surface.classify({name=name, param2=0}, false).kind == "obstacle", name)
        assert(not surface.trunk_nodes[name], name)
    end
end)
test("hanging mangrove propagules are plain replaceable plants, not trunks", function()
    local propagule = surface.classify({name="mcl_mangrove:hanging_propagule_1", param2=0}, false)
    assert(propagule.kind == "replaceable" and propagule.material == "mcl_mangrove:hanging_propagule_1")
    assert(propagule.node_param2 == nil)
    assert(not surface.trunk_nodes["mcl_mangrove:hanging_propagule_1"])
    assert(surface.classify({name="mcl_mangrove:hanging_propagule_1"}, true).kind == "obstacle")
end)
print("ok - " .. count .. " surface inspection tests")
