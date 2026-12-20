-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure road material families. A road is recognised by block name, so every
-- check that used to compare against the cobble names goes through here. Skinning
-- picks a family from the biome under each column (see BIOME_RULES; desert maps
-- to smooth red sandstone) and wears a share of cobble full blocks to other
-- families (see WEAR); a jungle road is split into mossy edges and cobble centre
-- (see TWO_TONE); all families are listed so recognition and skinning share
-- one table.
--
-- Each non-cobble family's `full` block is not painted onto the open surface by
-- worldgen (checked against VoxeLibre). Plain smooth sandstone is deliberately
-- not a family because VoxeLibre desert village paths use it. Stone brick, mossy stone brick and mossy cobble do appear in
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

-- Two-tone: a family listed here is split across the road's width. Edge columns
-- take the family with probability edge_share, centre columns with centre_share;
-- otherwise the column takes `inner`. Shares are probabilities of the listed family.
-- An `inner` cobble pick still wears (about 10% of cobble wears to mossy), so the
-- shares are set a little low: the road shows about 20% mossy in the centre and
-- 80% at the edges.
materials.TWO_TONE = {mossy_cobble={inner='cobble', centre_share=0.11, edge_share=0.78}}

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
local function salted_hash(x, z, salt)
    x, z = math.floor(x), math.floor(z)
    local h = scramble(x % HASH_MOD)
    h = scramble((h + z % HASH_MOD) % HASH_MOD)
    return scramble((h + salt) % HASH_MOD)
end
function materials.wear_hash(x, z) return salted_hash(x, z, 7919) end
-- Two-tone pick: its own salt, sampled at a shifted column with one more scramble
-- so it is not correlated with wear or blending.
local TWO_TONE_SALT = 611953
local function two_tone_hash(x, z)
    return scramble(salted_hash(x - 31337, z + 7, TWO_TONE_SALT)) / HASH_MOD
end
-- Border mixing must not be correlated with wear. A different final salt alone
-- is not enough (the two came out mutually exclusive), so the blend hash also
-- samples the field at a shifted column and runs one more scramble round.
local BLEND_SALT = 104729
-- Mixes two families at a column: returns b with probability t, else a. t<=0 is
-- always a and t>=1 always b. Deterministic in (x, z); shared with any future
-- paving that fades between two materials.
function materials.blend(a, b, t, x, z)
    if t <= 0 then return a end
    if t >= 1 then return b end
    return scramble(salted_hash(x + 40009, z + 90001, BLEND_SALT)) / HASH_MOD < t and b or a
end

-- Biome to family. VoxeLibre biome names are matched by lowercase substring in
-- order, first hit wins (so MangroveSwamp is swamp, not anything later). No match,
-- or an unknown biome, is cobble. Desert uses smooth red sandstone because
-- VoxeLibre desert villages already pave paths with smooth sandstone.
materials.BIOME_RULES = {
    {'desert', 'smooth_red_sandstone'}, {'mesa', 'smooth_red_sandstone'},
    {'taiga', 'stone_brick'}, {'iceplains', 'stone_brick'},
    {'swamp', 'mud_brick'}, {'mangrove', 'mud_brick'},
    {'jungle', 'mossy_cobble'},
}
function materials.family_for_biome(name)
    if type(name) ~= 'string' then return materials.default end
    name = name:lower()
    for _, rule in ipairs(materials.BIOME_RULES) do
        if name:find(rule[1], 1, true) then return by_id[rule[2]] end
    end
    return materials.default
end

-- Biome sampling is bounded: the biome is asked once per BLEND_CELL x BLEND_CELL
-- cell and height band (at the cell centre, at the band's middle y, so the answer
-- is a pure function of (cell, band) whatever order columns arrive in) and cached,
-- plus at most the neighbouring cell across the nearest cell edge. A column mixes
-- its own cell's family with that neighbour's, the neighbour's share falling
-- linearly from 1/2 at the shared edge to 0 at the cell centre, so a border fades
-- over about one cell width. `biome_at(x, y, z)` returns a biome name or nil.
materials.BLEND_CELL = 6
materials.BLEND_BAND = 8
function materials.family_sampler(biome_at)
    local cache = {}
    local N = materials.BLEND_CELL
    local B = materials.BLEND_BAND
    local function cell_family(cx, cz, y)
        local band = math.floor(y / B)
        local k = cx .. ':' .. cz .. ':' .. band
        local f = cache[k]
        if not f then
            local ok, name = pcall(biome_at, cx * N + math.floor(N / 2), band * B + math.floor(B / 2), cz * N + math.floor(N / 2))
            f = materials.family_for_biome(ok and name or nil)
            cache[k] = f
        end
        return f
    end
    return function(x, y, z)
        local cx, cz = math.floor(x / N), math.floor(z / N)
        local own = cell_family(cx, cz, y)
        -- Offset from the cell centre; the larger axis picks the nearer edge.
        local ox, oz = x + 0.5 - (cx * N + N / 2), z + 0.5 - (cz * N + N / 2)
        local nx, nz, d = cx, cz, 0
        if math.abs(ox) >= math.abs(oz) then nx = cx + (ox < 0 and -1 or 1); d = math.abs(ox)
        else nz = cz + (oz < 0 and -1 or 1); d = math.abs(oz) end
        local other = cell_family(nx, nz, y)
        if other == own then return own end
        return materials.blend(own, other, 0.5 * (1 - d / (N / 2)), x, z)
    end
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

-- Edge test for a road column. Count contiguous road columns through it along X
-- and along Z (each run capped at RUN_CAP steps either way). The shorter run is the
-- cross-section: a column at either end of it is an edge. On a tie (diagonals keep
-- 4 nodes per X column and Z row) it is an edge at the end of either run. A segment
-- end is long along travel, so its middle columns stay centre.
local RUN_CAP = 8
local function column_key(x, z) return x .. ':' .. z end
local function run(road, x, z, dx, dz)
    local before, after = 0, 0
    while before < RUN_CAP and road[column_key(x - (before + 1) * dx, z - (before + 1) * dz)] do before = before + 1 end
    while after < RUN_CAP and road[column_key(x + (after + 1) * dx, z + (after + 1) * dz)] do after = after + 1 end
    return before + after + 1, before == 0 or after == 0
end
local function is_edge(road, x, z)
    local lx, ex = run(road, x, z, 1, 0)
    local lz, ez = run(road, x, z, 0, 1)
    if lx < lz then return ex end
    if lz < lx then return ez end
    return ex or ez
end
-- The family a column really uses: a TWO_TONE family is replaced by its inner
-- family on centre or edge columns the hash does not pick.
local function two_tone(road, x, z, f)
    local t = f and materials.TWO_TONE[f.id]
    if not t then return f end
    local share = is_edge(road, x, z) and t.edge_share or t.centre_share
    if two_tone_hash(x, z) < share then return f end
    return by_id[t.inner]
end

-- Skinning: the node name for one layout column. The answer depends only on
-- (x, z) and kind (no randomness) so rebuilds and repairs reproduce the same
-- blocks. `base` is the biome family (default cobble). Slabs and stairs use it.
-- Wear only replaces cobble full blocks: a biome family is already a deliberate
-- look, and wearing it to cobble-family blocks would undo that.
function materials.skin_node(x, y, z, kind, param2, base)
    local f = base or materials.default
    if kind == 'full' and f == materials.default then f = materials.wear_family(x, z) or f end
    return f[kind], param2
end
-- Maps a road_shapes.layout result to skinned nodes in the same order.
-- `biome_at(x, y, z)` (optional) names the biome; without it the road is cobble.
function materials.skin(layout, biome_at)
    local result = {}
    local sample = biome_at and materials.family_sampler(biome_at)
    local road = {}
    for _, q in ipairs(layout) do road[column_key(q.x, q.z)] = true end
    for i, q in ipairs(layout) do
        local kind = materials.kind_of(q.name)
        if not kind then return nil, 'layout contains a non-road node' end
        if q.fixed then
            -- A fixed (preserved) node keeps its own family.
            result[i] = {x=q.x, y=q.y, z=q.z, name=q.name, param2=q.param2}
        else
            local base = sample and sample(q.x, q.y, q.z)
            base = two_tone(road, q.x, q.z, base)
            local name, param2 = materials.skin_node(q.x, q.y, q.z, kind, q.param2, base)
            if not name then return nil, 'family has no node for shape' end
            result[i] = {x=q.x, y=q.y, z=q.z, name=name, param2=param2}
        end
    end
    return result
end
return materials
