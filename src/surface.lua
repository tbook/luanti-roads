-- SPDX-License-Identifier: GPL-3.0-or-later
-- Read-only VoxeLibre adapter. No engine calls occur after snapshot creation.
local surface = {}
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
local classes = {}
local walkable_leaves = {}
-- Seasons variants and sweet berry growth stages classify as the node they
-- replace. classify reports the base name as the material, so a season change
-- or growth between planning and construction does not look like a new node.
local same_as = {}
local function allow(kind, names)
    for _, name in ipairs(names) do classes[name] = kind end
end
allow("natural", {"mcl_core:stone", "mcl_core:dirt", "mcl_core:dirt_with_grass",
    "mcl_core:dirt_with_grass_snow", "mcl_core:coarse_dirt", "mcl_core:grass_path", "mcl_core:mycelium",
    "mcl_core:podzol", "mcl_core:redsand", "mcl_mud:mud", "mcl_mangrove:mangrove_mud_roots",
    "mcl_colorblocks:hardened_clay", "mcl_colorblocks:hardened_clay_red",
    "mcl_colorblocks:hardened_clay_orange", "mcl_colorblocks:hardened_clay_yellow",
    "mcl_colorblocks:hardened_clay_brown", "mcl_colorblocks:hardened_clay_white",
    "mcl_colorblocks:hardened_clay_silver",
    "mcl_core:sand", "mcl_core:gravel", "mcl_core:clay", "mcl_core:sandstone",
    "mcl_core:granite", "mcl_core:andesite", "mcl_core:diorite", "mcl_core:snowblock",
    "mcl_core:cobble", "mcl_core:stone_with_coal", "mcl_core:stone_with_iron",
    "mcl_core:stone_with_gold", "mcl_core:stone_with_redstone", "mcl_core:stone_with_redstone_lit",
    "mcl_core:stone_with_lapis", "mcl_core:stone_with_emerald", "mcl_core:stone_with_diamond",
    "mcl_copper:stone_with_copper"})
-- Road family full blocks classify like cobble: an existing road is ground a new road may join or cross.
-- Their slabs and stairs are obstacles, as cobble ones are.
for _, family in ipairs(materials.families) do allow("natural", {family.full}) end
local leaves = {"mcl_core:leaves", "mcl_core:darkleaves", "mcl_core:jungleleaves",
    "mcl_core:acacialeaves", "mcl_core:spruceleaves", "mcl_core:birchleaves",
    "mcl_mangrove:mangroveleaves"}
local trees = {}
for _, base in ipairs({"tree", "darktree", "jungletree", "acaciatree", "sprucetree", "birchtree",
    "stripped_oak", "stripped_dark_oak", "stripped_jungle", "stripped_acacia",
    "stripped_spruce", "stripped_birch"}) do
    trees[#trees+1] = "mcl_core:" .. base
    trees[#trees+1] = "mcl_core:" .. base .. "_bark"
end
for _, base in ipairs({"mangrove_tree", "mangrove_stripped"}) do
    trees[#trees+1] = "mcl_mangrove:" .. base
    trees[#trees+1] = "mcl_mangrove:" .. base .. "_bark"
end
-- Open mangrove root tangle: cleared like trunks. Trunks stand on it, so it is
-- a trunk node too. Waterlogged roots are not listed: they stay obstacles.
trees[#trees+1] = "mcl_mangrove:mangrove_roots"
-- Growing bamboo stalks: cleared like trunks, and the stalk above a cut goes
-- with them (build.clear_trunks). Stalk nodes use paramtype "light", so their
-- param2 stays 0. Crafted bamboo blocks, planks and the like are not listed.
for _, name in ipairs({"mcl_bamboo:bamboo", "mcl_bamboo:bamboo_1", "mcl_bamboo:bamboo_2",
    "mcl_bamboo:bamboo_3", "mcl_bamboo:bamboo_endcap"}) do
    trees[#trees+1] = name
end
for _, name in ipairs(leaves) do
    trees[#trees+1] = name
    trees[#trees+1] = name .. "_orphan"
end
-- Seasons leaf variants (and their _orphan forms) stand in for the base leaves.
for _, group in ipairs({
    {base="mcl_core:leaves", names={"oak_leaves_spring", "oak_leaves_fall_red",
        "oak_leaves_fall_yellow", "oak_leaves_winter"}},
    {base="mcl_core:darkleaves", names={"dark_oak_leaves_spring", "dark_oak_leaves_fall_red",
        "dark_oak_leaves_fall_yellow", "dark_oak_leaves_winter"}},
    {base="mcl_core:birchleaves", names={"birch_leaves_spring", "birch_leaves_fall",
        "birch_leaves_winter"}},
    {base="mcl_core:spruceleaves", names={"spruce_leaves_winter"}},
}) do
    for _, name in ipairs(group.names) do
        local variant = "seasons:" .. name
        same_as[variant] = group.base
        same_as[variant .. "_orphan"] = group.base .. "_orphan"
        trees[#trees+1] = variant
        trees[#trees+1] = variant .. "_orphan"
    end
end
allow("replaceable", trees)
allow("replaceable", leaves)
for _, name in ipairs(trees) do walkable_leaves[name] = true end
local tree_nodes = {}
for _, name in ipairs(trees) do tree_nodes[name] = true end
-- Trunk and bark nodes only (trees minus every leaf form).
local leaf_nodes = {}
for _, name in ipairs(leaves) do leaf_nodes[name] = true; leaf_nodes[name .. "_orphan"] = true end
for name in pairs(same_as) do if tree_nodes[name] then leaf_nodes[name] = true end end
local trunk_nodes = {}
for _, name in ipairs(trees) do if not leaf_nodes[name] then trunk_nodes[name] = true end end
surface.trunk_nodes = trunk_nodes
allow("replaceable", {"mcl_flowers:tallgrass", "mcl_flowers:fern",
    "mcl_flowers:double_fern", "mcl_flowers:double_fern_top",
    "mcl_flowers:clover", "mcl_flowers:fourleaf_clover", "mcl_core:deadbush",
    "mcl_flowers:poppy", "mcl_flowers:dandelion", "mcl_flowers:oxeye_daisy",
    "mcl_flowers:tulip_orange", "mcl_flowers:tulip_pink", "mcl_flowers:tulip_red",
    "mcl_flowers:tulip_white", "mcl_flowers:allium", "mcl_flowers:azure_bluet",
    "mcl_flowers:blue_orchid", "mcl_flowers:lily_of_the_valley", "mcl_flowers:cornflower",
    "mcl_core:vine", "mcl_core:snow", "mcl_mushrooms:mushroom_brown", "mcl_mushrooms:mushroom_red"})
-- Seasons grass blocks, tall grass, and dormant flower stumps (seasons mod).
allow("natural", {"seasons:dirt_with_grass_spring", "seasons:dirt_with_grass_winter"})
same_as["seasons:dirt_with_grass_spring"] = "mcl_core:dirt_with_grass"
same_as["seasons:dirt_with_grass_winter"] = "mcl_core:dirt_with_grass"
allow("replaceable", {"seasons:tallgrass_spring", "seasons:tallgrass_winter"})
same_as["seasons:tallgrass_spring"] = "mcl_flowers:tallgrass"
same_as["seasons:tallgrass_winter"] = "mcl_flowers:tallgrass"
-- Dormant stumps exist for each replaceable small flower above. Wither rose is
-- not replaceable and has no stump here.
for _, base in ipairs({"mcl_flowers:fern", "mcl_flowers:dandelion", "mcl_flowers:poppy",
    "mcl_flowers:oxeye_daisy", "mcl_flowers:tulip_orange", "mcl_flowers:tulip_pink",
    "mcl_flowers:tulip_red", "mcl_flowers:tulip_white", "mcl_flowers:allium",
    "mcl_flowers:azure_bluet", "mcl_flowers:blue_orchid", "mcl_flowers:lily_of_the_valley",
    "mcl_flowers:cornflower"}) do
    local stump = "seasons:" .. (base:gsub(":", "_")) .. "_dormant"
    allow("replaceable", {stump})
    same_as[stump] = base
end
-- Double grass is a two-node plant cleared like double fern: the bottom and
-- top halves must both match (see TALL_TOP in planner, edges and builder).
-- Seasons' double grass variants stand in for the base names.
allow("replaceable", {"mcl_flowers:double_grass", "mcl_flowers:double_grass_top"})
for _, name in ipairs({"seasons:double_grass_spring", "seasons:double_grass_winter"}) do
    allow("replaceable", {name})
    same_as[name] = "mcl_flowers:double_grass"
end
for _, name in ipairs({"seasons:double_grass_top_spring", "seasons:double_grass_top_winter"}) do
    allow("replaceable", {name})
    same_as[name] = "mcl_flowers:double_grass_top"
end
-- Sweet berry bushes (stages 0-3) are small single-node plants that roads may
-- clear; growth swaps the stage name, so every stage reports stage 0.
-- Deliberately not replaceable: saplings (planted by players to grow trees),
-- other double-tall flowers such as sunflower and lilac (multi-node; only
-- double fern and double grass have paired handling), waterlily (water
-- surface), wither rose (harmful), sugar cane and cactus (stacked columns),
-- and crops.
local berry = "mcl_farming:sweet_berry_bush_"
allow("replaceable", {berry .. "0", berry .. "1", berry .. "2", berry .. "3"})
for stage = 1, 3 do same_as[berry .. stage] = berry .. "0" end
-- Hanging mangrove propagules: small non-walkable plants under mangrove leaves.
allow("replaceable", {"mcl_mangrove:hanging_propagule_1"})
allow("water", {"mcl_core:water_source", "mcl_core:water_flowing"})
classes.air = "air"

function surface.classify(node, metadata)
    if not node or not node.name or node.name == "ignore" or metadata == nil then
        return {kind="unknown"}
    end
    if metadata then return {kind="obstacle", material=node.name} end
    local kind = classes[node.name] or "obstacle"
    return {kind=kind, material=kind ~= "air" and (same_as[node.name] or node.name) or nil,
        node_param2=tree_nodes[node.name] and (node.param2 or 0) or nil}
end

-- Name used to compare a world node with a surveyed or planned material.
function surface.canonical(name) return same_as[name] or name end

-- Seasons bookkeeping keys: integer epochs the mod stamps on grass, leaves,
-- flowers, snow, ice, water and air after terrain generation. They do not
-- protect a node. Any other field (unknown seasons: keys included) or any
-- inventory still counts as metadata.
local bookkeeping = {}
for _, key in ipairs({"seasons:leaf_epoch", "seasons:melt_epoch", "seasons:flower_epoch",
    "seasons:flower_dormancy_epoch", "seasons:flower_managed"}) do bookkeeping[key] = true end
surface.bookkeeping_keys = bookkeeping

-- Metadata is rejected even on otherwise recognized natural materials, except
-- for the Seasons bookkeeping keys above.
function surface.engine_access(engine)
    return {
        get_node = function(pos) return engine.get_node_or_nil(pos) end,
        has_metadata = function(pos)
            local data = engine.get_meta(pos):to_table()
            if not data then return nil end
            for key in pairs(data.fields or {}) do
                if not bookkeeping[key] then return true end
            end
            -- Any inventory list counts, as before; an empty inventory table does not.
            return data.inventory ~= nil and next(data.inventory) ~= nil
        end,
        is_protected = function(pos, owner) return engine.is_protected(pos, owner) end,
        get_natural_light = function(pos, time) return engine.get_natural_light(pos, time) end,
    }
end

local function integer(n) return type(n) == "number" and n == math.floor(n) and math.abs(n) <= 31000 end
local function error_result(code, reason) return nil, {code=code, reason=reason} end

-- access supplies get_node(pos), has_metadata(pos), is_protected(pos, owner),
-- and get_natural_light(pos, time_of_day).
-- All must read only, and report missing/unloaded data as nil. Snapshot memory
-- is proportional to the number of columns, while reads are bounded by volume.
function surface.inspect(bounds, owner, access, classify)
    classify = classify or surface.classify
    if type(bounds) ~= "table" or type(owner) ~= "string" or type(access) ~= "table"
        or type(access.get_node) ~= "function" or type(access.has_metadata) ~= "function"
        or type(access.is_protected) ~= "function" or type(access.get_natural_light) ~= "function"
        or type(classify) ~= "function" then
        return error_result("invalid_config", "missing bounds, owner, or read functions")
    end
    for _, key in ipairs({"min_x", "max_x", "min_y", "max_y", "min_z", "max_z"}) do
        if not integer(bounds[key]) then return error_result("invalid_config", "invalid bounds") end
    end
    local nx, ny, nz = bounds.max_x-bounds.min_x+1, bounds.max_y-bounds.min_y+1, bounds.max_z-bounds.min_z+1
    if nx <= 0 or ny <= 0 or nz <= 0 or nx * ny * nz > 2000000 then
        return error_result("survey_budget", "invalid or oversized inspection window")
    end
    local b = {}; for k,v in pairs(bounds) do b[k] = v end
    local columns = {}
    for x = b.min_x, b.max_x do
        for z = b.min_z, b.max_z do
            local nodes, ground, blocked, blockers, unknown = {}, nil, nil, {}, false
            for y = b.max_y, b.min_y, -1 do
                local pos = {x=x,y=y,z=z}
                local node = access.get_node(pos)
                local metadata
                if node then metadata = access.has_metadata(pos) end
                local entry = classify(node, metadata)
                nodes[y] = entry
                if entry.kind == "unknown" then unknown = true end
                if not ground then
                    if entry.kind == "natural" then ground = y
                    elseif entry.kind == "water" then
                        blocked = blocked or "water"
                        if #blockers<2 then blockers[#blockers+1] = {y=y, kind=entry.kind, material=entry.material,
                            param2=node and node.param2 or 0} end
                    elseif entry.kind == "obstacle" then
                        blocked = blocked or "structure"
                        if #blockers<2 then blockers[#blockers+1] = {y=y, kind=entry.kind, material=entry.material,
                            param2=node and node.param2 or 0} end
                    end
                end
            end
            local col
            local daylight_ok, daylight = pcall(access.get_natural_light, {x=x,y=b.max_y,z=z}, 0.5)
            if unknown or nodes[b.max_y].kind ~= "air" or not daylight_ok or daylight ~= 15 then
                col = {status="unknown", reason="outdoor daylight unavailable"}
            elseif not ground or ground-3 < b.min_y or ground+5 > b.max_y then
                col = {status="unknown", reason="incomplete or clipped surface window"}
            else
                local band = {}
                for offset = -3, 5 do
                    local y = ground + offset
                    local entry = nodes[y]
                    local protected = access.is_protected({x=x,y=y,z=z}, owner)
                    if type(protected) ~= "boolean" then entry = {kind="unknown"}; protected = false end
                    band[offset] = {kind=entry.kind, material=entry.material, node_param2=entry.node_param2, protected=protected}
                end
                local material=nodes[ground].material
                -- Grass paths have a 15/16-height collision box. Use a full
                -- dirt block when a raised road needs fill, while retaining
                -- the surveyed path identity for expectations and rechecks.
                local fill_material=material == "mcl_core:grass_path" and "mcl_core:dirt" or material
                col = {status=blocked or "ok", ground_y=ground, material=material,
                    fill_material=fill_material, band=band, blockers=blockers,
                    reason=blocked and "obstruction above ground" or nil}
            end
            columns[x .. ":" .. z] = col
        end
    end
    return {version=1, bounds=b, owner=owner, get_column=function(x,z)
        if x < b.min_x or x > b.max_x or z < b.min_z or z > b.max_z then return {status="outside"} end
        return columns[x .. ":" .. z] or {status="unknown", reason="missing column"}
    end}
end

-- Engine player reference position is converted using its actual collision box.
function surface.player_feet(player)
    local pos, props = player:get_pos(), player:get_properties()
    if not pos or not props or not props.collisionbox or type(props.collisionbox[2]) ~= "number" then return nil end
    return {x=pos.x, y=pos.y + props.collisionbox[2], z=pos.z}
end

local function round(v) return math.floor(v + 0.5) end
local function distance(a,b) return math.sqrt((a.x-b.x)^2 + (a.z-b.z)^2) end
-- seeded: the feet are an aim point, not a player standing spot, so leaves and
-- trunks above it do not reject it. Water, structures and unknown ground still do.
local function ground(snapshot, feet, seeded)
    if type(feet) ~= "table" or type(feet.x) ~= "number" or type(feet.y) ~= "number" or type(feet.z) ~= "number" then return nil end
    local x,z = round(feet.x),round(feet.z)
    local col = snapshot.get_column(x,z)
    if col.status ~= "ok" or math.abs(feet.y - (col.ground_y+0.5)) > 0.5 then return nil end
    -- VoxeLibre leaves are full walkable blocks; tallgrass and the other
    -- explicitly allowed small plants are nonwalkable and do not support feet.
    if not seeded and walkable_leaves[col.band[1].material] then return nil end
    return {x=x,y=col.ground_y,z=z}
end
surface.ground = ground
function surface.endpoints(snapshot, first, second, seeded_goal)
    local a,b = ground(snapshot,first),ground(snapshot,second,seeded_goal)
    if not a or not b or distance(first, second) > 192 then return error_result("invalid_endpoint", "invalid requested ground") end
    local x,z = a.x+4*round((second.x-a.x)/4), a.z+4*round((second.z-a.z)/4)
    local col = snapshot.get_column(x,z)
    if col.status ~= "ok" or distance(second, {x=x,z=z}) > 3 or math.abs(col.ground_y-b.y) > 2 then
        return error_result("invalid_endpoint", "invalid snapped ground")
    end
    local resolved = {x=x,y=col.ground_y,z=z}
    if distance(a,resolved) == 0 or distance(a,resolved) > 192 then return error_result("invalid_endpoint", "invalid resolved distance") end
    local function copy(p) return {x=p.x,y=p.y,z=p.z} end
    return {start={requested=copy(first),ground=a,resolved=copy(a)},
        goal={requested=copy(second),ground=b,resolved=resolved}}
end
return surface
