-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure road material families. A road is recognised by block name, so every
-- check that used to compare against the cobble names goes through here. Skinning
-- builds cobble, with a share of full blocks worn to other families (see WEAR);
-- the other families are listed so recognition and skinning have one table.
--
-- Each non-cobble family's `full` block is not painted onto the open surface by
-- worldgen (checked against VoxeLibre: village paths use smooth sandstone, so it
-- is not a family). Stone brick, mossy stone brick and mossy cobble do appear in
-- structures such as strongholds, igloos, ruined portals, dungeons and village
-- buildings; that is accepted because they are rare on open ground. Cobble is the
-- existing exception: surface.lua already treats it as ground so a road can cross
-- an older road. `slab` and `stair` name the VoxeLibre half-height and stair
-- variants; every listed family has its own.
local materials = {}

local COBBLE = {id='cobble', full='mcl_core:cobble',
    slab='mcl_stairs:slab_cobble', stair='mcl_stairs:stair_cobble'}
local function family(id, full, sub)
    return {id=id, full=full, slab='mcl_stairs:slab_'..sub, stair='mcl_stairs:stair_'..sub}
end
local families = {
    COBBLE,
    family('mossy_cobble', 'mcl_core:mossycobble', 'mossycobble'),
    family('stone_brick', 'mcl_core:stonebrick', 'stonebrick'),
    family('mossy_stone_brick', 'mcl_core:stonebrickmossy', 'stonebrickmossy'),
    family('smooth_red_sandstone', 'mcl_core:redsandstonesmooth2', 'redsandstonesmooth2'),
    family('mud_brick', 'mcl_mud:mud_bricks', 'mud_brick'),
    family('polished_andesite', 'mcl_core:andesite_smooth', 'andesite_smooth'),
    family('polished_granite', 'mcl_core:granite_smooth', 'granite_smooth'),
}
materials.families = families
materials.default = COBBLE

-- Allowed param2 values per shape kind, shared by every family. VoxeLibre
-- stair facedir points toward the high half (see road_shapes.lua).
local PARAM2 = {full={[0]=true}, slab={[0]=true}, stair={[0]=true,[1]=true,[2]=true,[3]=true}}

local by_id, by_name = {}, {}
for _, f in ipairs(families) do
    by_id[f.id] = f
    by_name[f.full] = {family=f, kind='full'}
    by_name[f.slab] = by_name[f.slab] or {family=f, kind='slab'}
    by_name[f.stair] = by_name[f.stair] or {family=f, kind='stair'}
end

local function kind_of(name, kind)
    local entry = type(name) == 'string' and by_name[name]
    return entry and entry.kind == kind or false
end
function materials.is_road_full(name) return kind_of(name, 'full') end
function materials.is_road_slab(name) return kind_of(name, 'slab') end
function materials.is_road_stair(name) return kind_of(name, 'stair') end
function materials.is_road(name) return type(name) == 'string' and by_name[name] ~= nil end
-- Shape kind ('full', 'slab' or 'stair') of a road node name, or nil.
function materials.kind_of(name)
    local entry = type(name) == 'string' and by_name[name]
    return entry and entry.kind or nil
end
-- Family a road node name belongs to. A slab or stair shared through the cobble
-- fallback belongs to cobble.
function materials.family_of(name)
    local entry = type(name) == 'string' and by_name[name]
    return entry and entry.family or nil
end
function materials.family(id) return by_id[id] end
-- True when a road node of this name may carry this param2.
function materials.shape_ok(name, param2)
    local entry = type(name) == 'string' and by_name[name]
    return entry and PARAM2[entry.kind][param2] == true or false
end

-- Settlement-built roads (Towns exits, Living Villages arrivals) are cobble. These
-- recognise only the default family, so a settlement's own brick floor never
-- satisfies a check that a cobble road is attached.
function materials.is_default_full(name) return name == materials.default.full end
function materials.is_default_slab(name) return name == materials.default.slab end
function materials.is_default_stair(name) return name == materials.default.stair end
function materials.is_default_road(name)
    return name == materials.default.full or name == materials.default.slab or name == materials.default.stair
end

-- Wear: a share of full road blocks is swapped for an older-looking family so
-- every road looks hand-laid. Tune here only. `rate` is the fraction of full
-- blocks that wear; `mix` weights pick the family for a worn block. Slabs and
-- stairs always stay cobble.
materials.WEAR = {rate=0.15, mix={
    {id='mossy_cobble', weight=70},
    {id='polished_andesite', weight=15},
    {id='stone_brick', weight=15},
}}

-- Deterministic hash of a column (x, z) into [0, HASH_MOD). Pure Lua 5.1 and
-- exact: every product stays below 2^53. Multiply-and-fold rounds are
-- non-linear, so the output has no stripes or grid. y is never an input.
local HASH_MOD = 16777216 -- 2^24
local function scramble(h)
    h = (h * 2654435 + 40503) % HASH_MOD
    h = (h + math.floor(h / 65536)) % HASH_MOD
    h = (h * 40503 + 9461) % HASH_MOD
    h = (h + math.floor(h / 4096)) % HASH_MOD
    return h
end
function materials.wear_hash(x, z)
    x, z = math.floor(x), math.floor(z)
    local h = scramble(x % HASH_MOD)
    h = scramble((h + z % HASH_MOD) % HASH_MOD)
    return scramble((h + 7919) % HASH_MOD)
end
-- Family a full block at (x, z) wears to, or nil when it stays cobble.
function materials.wear_family(x, z)
    local u = materials.wear_hash(x, z) / HASH_MOD
    if u >= materials.WEAR.rate then return nil end
    -- u is uniform on [0, rate), so v is uniform on [0, 1) for the mix pick.
    local v = u / materials.WEAR.rate
    local total = 0
    for _, entry in ipairs(materials.WEAR.mix) do total = total + entry.weight end
    local acc = 0
    for _, entry in ipairs(materials.WEAR.mix) do
        acc = acc + entry.weight / total
        if v < acc then return by_id[entry.id] end
    end
    return by_id[materials.WEAR.mix[#materials.WEAR.mix].id]
end

-- Skinning: the node name for one layout column. The answer depends only on
-- (x, z) and kind (no randomness) so rebuilds and repairs reproduce the same
-- blocks. Only full blocks may wear; slabs and stairs stay cobble.
function materials.skin_node(x, y, z, kind, param2)
    local f = materials.default
    if kind == 'full' then f = materials.wear_family(x, z) or f end
    return f[kind], param2
end
-- Maps a road_shapes.layout result to skinned nodes in the same order.
function materials.skin(layout)
    local result = {}
    for i, q in ipairs(layout) do
        local kind = materials.kind_of(q.name)
        if not kind then return nil, 'layout contains a non-road node' end
        if q.fixed then
            -- A fixed (preserved) node keeps its own family.
            result[i] = {x=q.x, y=q.y, z=q.z, name=q.name, param2=q.param2}
        else
            local name, param2 = materials.skin_node(q.x, q.y, q.z, kind, q.param2)
            if not name then return nil, 'family has no node for shape' end
            result[i] = {x=q.x, y=q.y, z=q.z, name=name, param2=param2}
        end
    end
    return result
end
return materials
