-- SPDX-License-Identifier: GPL-3.0-or-later
-- Seasons bookkeeping metadata, regrown grass and thin snow at a road end (#161).
-- Unit checks of the metadata allowlist and the seam tolerance, then an
-- extension built end to end over the growth harness.
local surface = dofile('src/surface.lua')
local seam = dofile('src/seam.lua')
seam.set_canonical_name(surface.canonical)
local harness = dofile('tests/growth_fixture.lua').harness
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('seasons metadata '..name..': '..tostring(err)) end
    count = count + 1
end
local SEASONS_KEYS = {'seasons:leaf_epoch', 'seasons:melt_epoch', 'seasons:flower_epoch',
    'seasons:flower_dormancy_epoch', 'seasons:flower_managed'}
local function engine_with(data)
    return {get_node_or_nil = function() return {name = 'air'} end,
        get_meta = function() return {to_table = function() return data end} end,
        is_protected = function() return false end, get_natural_light = function() return 15 end}
end
local function has_metadata(data) return surface.engine_access(engine_with(data)).has_metadata({x = 0, y = 0, z = 0}) end

test('only the known Seasons bookkeeping keys are ignored', function()
    for _, key in ipairs(SEASONS_KEYS) do
        assert(has_metadata({fields = {[key] = '4'}, inventory = {}}) == false, key)
    end
    local all = {}
    for _, key in ipairs(SEASONS_KEYS) do all[key] = '1' end
    assert(has_metadata({fields = all, inventory = {}}) == false)
    assert(has_metadata({fields = {}, inventory = {}}) == false)
    assert(has_metadata({fields = {}}) == false and has_metadata({}) == false)
    assert(has_metadata(nil) == nil)
    -- A foreign key protects the node even beside bookkeeping keys.
    assert(has_metadata({fields = {['seasons:leaf_epoch'] = '1', infotext = 'sign'}, inventory = {}}) == true)
    assert(has_metadata({fields = {['seasons:leaf_epoch'] = '1', owner = 'x'}}) == true)
    assert(has_metadata({fields = {infotext = 'x'}, inventory = {}}) == true)
    -- Unknown seasons: keys are not bookkeeping.
    assert(has_metadata({fields = {['seasons:other'] = '1'}, inventory = {}}) == true)
    assert(has_metadata({fields = {['seasons:leaf_epoch_2'] = '1'}}) == true)
    -- Any inventory counts, with or without bookkeeping fields.
    assert(has_metadata({fields = {}, inventory = {main = {}}}) == true)
    assert(has_metadata({fields = {['seasons:melt_epoch'] = '1'}, inventory = {main = {'', ''}}}) == true)
end)

local function stub_seam_access(world, metadata)
    return {get_node = function(p) return world[p.x..':'..p.y..':'..p.z] end,
        has_metadata = function() return metadata end, is_protected = function() return false end}
end
local function never_timer() return false end
local function check(expected, actual)
    local world = {['0:0:0'] = actual}
    local p = {x = 0, y = 0, z = 0, name = expected.name, param2 = expected.param2, has_metadata = false, protected = false}
    return seam.check_patch({p}, stub_seam_access(world, false), 'alice', never_timer)
end
local function matches(expected, actual) return (check(expected, actual)) == true end
local DIRT, AIR = {name = 'mcl_core:dirt', param2 = 0}, {name = 'air', param2 = 0}

test('a seam accepts bare dirt regrown to covered grass', function()
    assert(matches(DIRT, {name = 'seasons:dirt_with_grass_spring', param2 = 13}))
    assert(matches(DIRT, {name = 'seasons:dirt_with_grass_winter', param2 = 13}))
    assert(matches(DIRT, {name = 'mcl_core:dirt_with_grass', param2 = 28}))
    -- Anything else is still a change.
    assert(not matches(DIRT, {name = 'mcl_core:stone', param2 = 0}))
    assert(not matches(DIRT, {name = 'mcl_core:podzol', param2 = 0}))
    assert(not matches(DIRT, {name = 'mcl_core:coarse_dirt', param2 = 0}))
    assert(not matches(DIRT, {name = 'air', param2 = 0}))
    assert(not matches({name = 'mcl_core:dirt', param2 = 3}, {name = 'mcl_core:dirt_with_grass', param2 = 3 + 10}))
    -- Only natural dirt: a different node never becomes grass, and road nodes never change.
    assert(not matches({name = 'mcl_core:stone', param2 = 0}, {name = 'mcl_core:dirt_with_grass', param2 = 0}))
    assert(not matches({name = 'mcl_core:cobble', param2 = 0}, {name = 'seasons:dirt_with_grass_spring', param2 = 13}))
    assert(not matches({name = 'mcl_stairs:slab_cobble', param2 = 0}, {name = 'mcl_core:dirt_with_grass', param2 = 0}))
end)

test('a seam accepts thin snow only where air was recorded', function()
    assert(matches(AIR, {name = 'mcl_core:snow', param2 = 0}))
    assert(not matches(AIR, {name = 'mcl_core:snow_2', param2 = 0}))
    assert(not matches(AIR, {name = 'mcl_core:snowblock', param2 = 0}))
    assert(not matches(AIR, {name = 'mcl_core:ice', param2 = 0}))
    assert(not matches(AIR, {name = 'mcl_core:stone', param2 = 0}))
    assert(not matches(AIR, {name = 'mcl_core:snow', param2 = 1}))
    -- Snow never replaces a recorded road or ground node.
    assert(not matches({name = 'mcl_core:cobble', param2 = 0}, {name = 'mcl_core:snow', param2 = 0}))
    assert(not matches({name = 'mcl_core:stone', param2 = 0}, {name = 'mcl_core:snow', param2 = 0}))
    assert(not matches({name = 'mcl_core:dirt', param2 = 0}, {name = 'mcl_core:snow', param2 = 0}))
    -- And road nodes stay exact.
    assert(not matches({name = 'mcl_core:cobble', param2 = 0}, {name = 'mcl_core:dirt_with_grass', param2 = 0}))
    assert(not matches({name = 'mcl_core:cobble', param2 = 0}, AIR))
end)

test('seam metadata and protection are still checked on tolerated nodes', function()
    local p = {x = 0, y = 0, z = 0, name = 'air', param2 = 0, has_metadata = false, protected = false}
    local world = {['0:0:0'] = {name = 'mcl_core:snow', param2 = 0}}
    assert(seam.check_patch({p}, stub_seam_access(world, false), 'alice', never_timer))
    local ok, err = seam.check_patch({p}, stub_seam_access(world, true), 'alice', never_timer)
    assert(not ok and err.code == 'seam_changed')
end)

----------------------------------------------------------------- end to end
local COBBLE = 'mcl_core:cobble'
local function key(p) return p.x..':'..p.y..':'..p.z end

-- A survey that classifies like the engine one: grass is natural ground and
-- thin snow is a replaceable node above it.
local function classified_columns(h)
    return function(x, z)
        local ground
        for y = 8, -8, -1 do
            local c = surface.classify(h.access.get_node({x = x, y = y, z = z}), false)
            if c.kind == 'natural' then ground = y; break end
        end
        local band = {}
        for offset = -3, 5 do
            local c = surface.classify(h.access.get_node({x = x, y = ground + offset, z = z}), false)
            band[offset] = {kind = c.kind, material = c.material, node_param2 = c.node_param2, protected = false}
        end
        local material = band[0].material
        return {status = 'ok', ground_y = ground, material = material, fill_material = material, band = band}
    end
end

local function seasons_world(snow_name)
    local h = harness()
    h.set(48, -1, 0, {name = 'mcl_core:dirt', param2 = 0})
    h.set(48, -1, 1, {name = 'mcl_core:dirt', param2 = 0})
    local status = h.seeded_road()
    local road_id = assert(h.growth:adopt(status.op_id, 'admin'))
    local record = assert(h.growth_store:load_record(h.road(road_id).last_segment_id))
    local seen = {}
    for _, p in ipairs(record.next_seam.preserved) do seen[key(p)] = p end
    assert(seen['48:-1:0'].name == 'mcl_core:dirt' and seen['48:1:0'].name == 'air', 'the seam recorded bare dirt and clear air')
    -- Seasons keys land on grass, snow and air after the seam was recorded.
    local fields = {}
    local engine = {get_node_or_nil = h.access.get_node, is_protected = function() return false end,
        get_natural_light = function() return 15 end,
        get_meta = function(p) return {to_table = function()
            return {fields = fields[key(p)] or {}, inventory = {}} end} end}
    h.access.has_metadata = surface.engine_access(engine).has_metadata
    h.set(48, -1, 0, {name = 'seasons:dirt_with_grass_winter', param2 = 13})
    h.set(48, -1, 1, {name = 'seasons:dirt_with_grass_spring', param2 = 13})
    fields['48:-1:0'] = {['seasons:leaf_epoch'] = '2'}
    fields['48:-1:1'] = {['seasons:flower_managed'] = '1', ['seasons:flower_epoch'] = '3'}
    for _, z in ipairs({-1, 0, 1}) do
        h.set(48, 1, z, {name = snow_name or 'mcl_core:snow', param2 = 0})
        fields['48:1:'..z] = {['seasons:melt_epoch'] = '5'}
    end
    h.set(44, 1, 0, {name = 'mcl_core:snow', param2 = 0})
    fields['44:1:0'] = {['seasons:melt_epoch'] = '5'}
    fields['44:2:0'] = {['seasons:melt_epoch'] = '5'}   -- leftover on air
    h.column_override = classified_columns(h)
    return h, road_id, fields
end

test('an extension builds from a seam with regrown grass, thin snow and Seasons metadata', function()
    local h, road_id = seasons_world()
    local before = h.writes
    local segment_id, cerr = h.run_cycle(road_id)
    if not segment_id then error(cerr.code..': '..tostring(cerr.reason)..' '..(cerr.position and key(cerr.position) or '')) end
    local road = h.road(road_id)
    assert(road.state == 'open' and road.revision == 2 and road.last_segment_id == segment_id,
        tostring(road.stop and road.stop.code)..': '..tostring(road.stop and road.stop.reason))
    assert(h.writes > before and h.writes - before < 500, 'the extension must write a bounded number of nodes')
    for _, z in ipairs({-1, 0, 1}) do
        assert(h.nodes['48:1:'..z].name == 'air', 'snow in the road clearance is cleared')
    end
    assert(h.nodes['48:-1:0'].name == 'seasons:dirt_with_grass_winter', 'grass under the road is left alone')
    assert(h.nodes['48:0:0'].name == COBBLE and h.nodes['144:0:0'].name == COBBLE)
    local record = assert(h.growth_store:load_record(segment_id))
    assert(record.seam_status == 'verified')
    -- The new seam derived from the snowy one is usable and verifies in the world.
    assert(h.growth:inspect(road_id, 'admin').world.status == 'matches_intended')
    assert(h.run_cycle(road_id), 'the following extension also continues')
    assert(h.road(road_id).state == 'open' and h.road(road_id).revision == 3)
end)

local function seam_node(h, road_id, x, y, z)
    local record = assert(h.growth_store:load_record(h.road(road_id).last_segment_id))
    for _, p in ipairs(record.next_seam.preserved) do
        if p.x == x and p.y == y and p.z == z then return p end
    end
end

test('the saved seam stays usable when snow settles again before the next extension', function()
    local h, road_id = seasons_world()
    h.set(144, -1, 0, {name = 'mcl_core:dirt', param2 = 0})
    assert(h.run_cycle(road_id))
    assert(seam_node(h, road_id, 144, -1, 0).name == 'mcl_core:dirt')
    h.set(144, 1, 0, {name = 'mcl_core:snow', param2 = 0})
    h.set(144, -1, 0, {name = 'seasons:dirt_with_grass_winter', param2 = 13})
    assert(h.growth:inspect(road_id, 'admin').world.status == 'matches_intended')
    assert(h.run_cycle(road_id))
    assert(h.road(road_id).state == 'open' and h.nodes['144:1:0'].name == 'air')
end)

local function stops_with(h, road_id, code)
    local _, err = h.run_cycle(road_id)
    local road = h.road(road_id)
    assert(road.state == 'stopped' or err, 'the road must not extend')
    local found = (road.stop and road.stop.code) or (err and err.code)
    assert(found == code, tostring(found))
    return road
end

test('other changes in the seam band still stop the extension without writes', function()
    local cases = {
        function(h) h.set(48, 1, 0, {name = 'mcl_core:snow_2', param2 = 0}) end,
        function(h) h.set(48, 1, 0, {name = 'mcl_core:snowblock', param2 = 0}) end,
        function(h) h.set(48, 2, 0, {name = 'mcl_core:stone', param2 = 0}) end,
        function(h) h.set(48, -1, 0, {name = 'mcl_core:gravel', param2 = 0}) end,
        function(h) h.set(48, 0, 0, {name = 'mcl_core:dirt_with_grass', param2 = 0}) end,
        function(h) h.set(48, 0, 1, {name = 'air', param2 = 0}) end,
        function(h) h.meta_key = '48:1:0' end,
    }
    for i, change in ipairs(cases) do
        local h, road_id, fields = seasons_world()
        change(h)
        if h.meta_key then fields[h.meta_key] = {infotext = 'sign'} end
        local writes = h.writes
        stops_with(h, road_id, 'seam_changed')
        assert(h.writes == writes and h.builds == 0, 'case '..i..' must not write')
    end
end)

print('ok - '..count..' Seasons metadata tests')
