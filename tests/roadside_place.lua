-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside placer (#194): rotated offsets, wall names, armchairs and the place() flow
-- against a fake engine.
local place = dofile('src/roadside_place.lua')
local count = 0
local function test(name, f) local ok, err = pcall(f); if not ok then error(name .. ': ' .. tostring(err)) end count = count + 1 end

local HUT = {x = 9, y = 9, z = 8}

test('hut door offsets match the measured rotation table (#194)', function()
    local door = {x = 4, y = 2, z = 2}
    local expected = {[0] = {4, 2, 2}, [90] = {2, 2, 4}, [180] = {4, 2, 5}, [270] = {5, 2, 4}}
    for rot, want in pairs(expected) do
        local o = place.rotate_offset(HUT, door, rot)
        assert(o.x == want[1] and o.y == want[2] and o.z == want[3],
            'rotation ' .. rot .. ': got ' .. o.x .. ',' .. o.y .. ',' .. o.z)
    end
end)

test('the door faces the nearest footprint edge, as in the table', function()
    -- Footprint is 9 x 8 at 0 and 180, 8 x 9 at 90 and 270.
    local faces = {[0] = '-Z', [90] = '-X', [180] = '+Z', [270] = '+X'}
    for rot, want in pairs(faces) do
        local sx, sz = HUT.x, HUT.z
        if rot == 90 or rot == 270 then sx, sz = sz, sx end
        local o = place.rotate_offset(HUT, {x = 4, y = 2, z = 2}, rot)
        local dist = {['-Z'] = o.z, ['+Z'] = sz - 1 - o.z, ['-X'] = o.x, ['+X'] = sx - 1 - o.x}
        local best, bd = nil, 99
        for face, d in pairs(dist) do if d < bd then best, bd = face, d end end
        assert(best == want, 'rotation ' .. rot .. ' faces ' .. tostring(best))
    end
end)

test('rotated offsets fill the turned footprint exactly once', function()
    local size = {x = 3, y = 2, z = 5}
    for _, rot in ipairs({0, 90, 180, 270}) do
        local sx, sz = size.x, size.z
        if rot == 90 or rot == 270 then sx, sz = sz, sx end
        local seen = {}
        for x = 0, size.x - 1 do for z = 0, size.z - 1 do
            local o = place.rotate_offset(size, {x = x, y = 0, z = z}, rot)
            assert(o.x >= 0 and o.x < sx and o.z >= 0 and o.z < sz, 'out of footprint at rot ' .. rot)
            local k = o.x .. ':' .. o.z
            assert(not seen[k], 'duplicate cell at rot ' .. rot)
            seen[k] = true
        end end
    end
end)

test('wall names recount connections and the straight-wall bit', function()
    local function group(name, g)
        if g == 'wall' then return name:match('^mcl_walls:') and 1 or 0 end
        if g == 'solid' then return name == 'mcl_core:stone' and 1 or 0 end
        if g == 'torch' then return name == 'mcl_torches:torch' and 1 or 0 end
        return 0
    end
    local function world(t)
        return function(dx, dy, dz) return t[dx .. ',' .. dy .. ',' .. dz] end
    end
    -- Wall between +X and -X walls: 1 + 4 = 5, straight along X.
    local at = world({['1,0,0'] = 'mcl_walls:cobble_0', ['-1,0,0'] = 'mcl_walls:cobble_0'})
    assert(place.wall_name('mcl_walls:cobble_0', at, group) == 'mcl_walls:cobble_5')
    -- Same, with a solid node above: + 11.
    at = world({['1,0,0'] = 'mcl_walls:cobble_0', ['-1,0,0'] = 'mcl_walls:cobble_0', ['0,1,0'] = 'mcl_core:stone'})
    assert(place.wall_name('mcl_walls:cobble_0', at, group) == 'mcl_walls:cobble_16')
    -- A torch above also counts.
    at = world({['1,0,0'] = 'mcl_walls:cobble_0', ['-1,0,0'] = 'mcl_walls:cobble_0', ['0,1,0'] = 'mcl_torches:torch'})
    assert(place.wall_name('mcl_walls:cobble_0', at, group) == 'mcl_walls:cobble_16')
    -- Corner: +Z and +X, 2 + 1 = 3, no straight bit.
    at = world({['0,0,1'] = 'mcl_walls:cobble_0', ['1,0,0'] = 'mcl_walls:cobble_0'})
    assert(place.wall_name('mcl_walls:cobble_0', at, group) == 'mcl_walls:cobble_3')
    -- Isolated post.
    assert(place.wall_name('mcl_walls:cobble_9', world({}), group) == 'mcl_walls:cobble_0')
    -- Names without a count are left alone.
    assert(place.wall_name('mcl_walls:cobble', world({}), group) == 'mcl_walls:cobble')
end)

test('armchair variants advance by the quarter turns', function()
    assert(place.turn_armchair('mcl_decor:armchair_brown', 1) == 'mcl_decor:armchair_1_brown')
    assert(place.turn_armchair('mcl_decor:armchair_1_brown', 1) == 'mcl_decor:armchair_2_brown')
    assert(place.turn_armchair('mcl_decor:armchair_1_brown', 3) == 'mcl_decor:armchair_brown')
    assert(place.turn_armchair('mcl_decor:armchair_3_brown', 2) == 'mcl_decor:armchair_1_brown')
    assert(place.turn_armchair('mcl_core:dirt', 1) == 'mcl_core:dirt')
end)

-- A 3 x 2 x 2 test schematic: wall run along X, a stone block, an armchair, a bed bottom,
-- a jukebox (whitelisted) and a stone with an on_construct that must not be called.
local function test_schematic()
    local size = {x = 3, y = 2, z = 2}
    local data = {}
    local function idx(x, y, z) return z * size.y * size.x + y * size.x + x + 1 end
    for i = 1, size.x * size.y * size.z do data[i] = {name = 'air', param2 = 0} end
    local function set(x, y, z, name, p2) data[idx(x, y, z)] = {name = name, param2 = p2 or 0} end
    set(0, 0, 0, 'mcl_core:dirt')
    set(0, 1, 0, 'mcl_walls:cobble_0')
    set(1, 1, 0, 'mcl_walls:cobble_0')
    set(2, 1, 0, 'mcl_core:stone')
    set(1, 1, 1, 'mcl_decor:armchair_brown', 0)
    set(2, 0, 1, 'mcl_beds:bed_red_bottom', 0)
    set(0, 1, 1, 'mcl_jukebox:jukebox', 0)
    return {size = size, data = data}
end

-- Fake engine: place_schematic writes the source nodes at their rotated offsets (no
-- param2 turning; the placer's own fixes are what is under test).
local function fake_engine(opts)
    opts = opts or {}
    local world, metas, constructed, placed = {}, {}, {}, {}
    local function key(p) return p.x .. ',' .. p.y .. ',' .. p.z end
    local schem = opts.schematic or test_schematic()
    local function group(name, g)
        if g == 'wall' then return name:match('^mcl_walls:') and 1 or 0 end
        if g == 'solid' then return (name == 'mcl_core:stone' or name == 'mcl_core:dirt') and 1 or 0 end
        -- Only the left/small halves carry the entity group, as in VoxeLibre.
        if g == 'chest_entity' then return (name == 'mcl_chests:chest_small' or name == 'mcl_chests:chest_left') and 1 or 0 end
        return 0
    end
    local engine = {
        read_schematic = function(path) placed.schematic_path = path; return schem end,
        load_sidecar = function(path) placed.sidecar_path = path; return opts.sidecar end,
        place_schematic = function(pos, path, rot, _, force)
            placed.rot = rot; placed.pos = pos; placed.force = force
            if opts.fail then return false end
            local r = tonumber(rot)
            for z = 0, schem.size.z - 1 do for y = 0, schem.size.y - 1 do for x = 0, schem.size.x - 1 do
                local src = schem.data[z * schem.size.y * schem.size.x + y * schem.size.x + x + 1]
                local o = place.rotate_offset(schem.size, {x = x, y = y, z = z}, r)
                world[key({x = pos.x + o.x, y = pos.y + o.y, z = pos.z + o.z})] = {name = src.name, param2 = src.param2}
            end end end
            return true
        end,
        get_node = function(p) return world[key(p)] or {name = 'air', param2 = 0} end,
        swap_node = function(p, node) world[key(p)] = {name = node.name, param2 = node.param2 or 0} end,
        get_meta = function(p)
            local k = key(p)
            metas[k] = metas[k] or {fields = {}, inv = {}}
            local m = metas[k]
            return {
                set_string = function(_, f, v) m.fields[f] = v end,
                get_inventory = function()
                    return {
                        get_size = function(_, list) return m.inv[list] and m.inv[list].size or 0 end,
                        set_size = function(_, list, n) m.inv[list] = m.inv[list] or {}; m.inv[list].size = n end,
                        set_list = function(_, list, items) m.inv[list] = m.inv[list] or {}; m.inv[list].items = items end,
                    }
                end,
            }
        end,
        get_item_group = group,
        registered_nodes = {
            ['mcl_jukebox:jukebox'] = {on_construct = function(p) constructed[#constructed + 1] = key(p) end},
            ['mcl_core:stone'] = {on_construct = function(p) constructed[#constructed + 1] = 'stone ' .. key(p) end},
        },
    }
    return engine, {world = world, metas = metas, constructed = constructed, placed = placed}
end

local ENTRY = {id = 'test', path = 'schematics/test.mts', data_path = 'schematics/test.lua'}
local MODPATH = '/mods/country_roads'
local POS = {x = 10, y = 5, z = 20}

test('rot 0 places, recounts walls, restores metadata and calls only whitelisted on_construct', function()
    local sidecar = {metadata = {{offset = {x = 2, y = 1, z = 0}, fields = {owner = 'x'},
        inventory = {main = {{name = 'mcl_core:dirt', count = 1}}}}}}
    local engine, st = fake_engine({sidecar = sidecar})
    local ok, res = place.place(ENTRY, POS, 0, MODPATH, engine)
    assert(ok == true, tostring(res))
    assert(st.placed.schematic_path == MODPATH .. '/schematics/test.mts')
    assert(st.placed.sidecar_path == MODPATH .. '/schematics/test.lua')
    assert(st.placed.rot == '0' and st.placed.force == true)
    local w = st.world
    assert(w['10,6,20'].name == 'mcl_walls:cobble_1', w['10,6,20'].name)
    assert(w['11,6,20'].name == 'mcl_walls:cobble_5', w['11,6,20'].name)
    assert(w['12,6,20'].name == 'mcl_core:stone')
    assert(w['11,6,21'].name == 'mcl_decor:armchair_brown')
    -- Bed bottom at offset (2,0,1); jukebox at (0,1,1) gets its on_construct; stone does not.
    assert(#res.beds == 1 and res.beds[1].x == 12 and res.beds[1].y == 5 and res.beds[1].z == 21)
    assert(#st.constructed == 1 and st.constructed[1] == '10,6,21', table.concat(st.constructed, ' | '))
    assert(res.box.min.x == 10 and res.box.min.y == 5 and res.box.min.z == 20)
    assert(res.box.max.x == 12 and res.box.max.y == 6 and res.box.max.z == 21)
    -- Metadata lands at the rotated offset (2,1,0) -> (12,6,20).
    local m = st.metas['12,6,20']
    assert(m.fields.owner == 'x')
    assert(m.inv.main.size == 1 and m.inv.main.items[1].name == 'mcl_core:dirt')
end)

test('rot 90 turns armchair and bed positions and swaps the box extents', function()
    local engine, st = fake_engine({sidecar = {}})
    local ok, res = place.place(ENTRY, POS, 90, MODPATH, engine)
    assert(ok == true, tostring(res))
    -- Armchair source (1,1,1) at rot 90 -> offset (1,1,1), variant turned once, param2 1.
    local a = st.world['11,6,21']
    assert(a.name == 'mcl_decor:armchair_1_brown' and a.param2 == 1, a.name .. ' ' .. tostring(a.param2))
    -- Bed source (2,0,1) at rot 90 -> offset (1,0,0).
    assert(#res.beds == 1 and res.beds[1].x == 11 and res.beds[1].y == 5 and res.beds[1].z == 20)
    -- Footprint 2 x 3 at 90.
    assert(res.box.max.x == 11 and res.box.max.z == 22)
end)

test('an unreadable sidecar stops before placement', function()
    local engine, st = fake_engine({sidecar = nil})
    local ok, reason = place.place(ENTRY, POS, 0, MODPATH, engine)
    assert(ok == nil and reason == 'unreadable sidecar')
    assert(st.world['10,5,20'] == nil and st.placed.rot == nil)
end)

test('a failed engine placement returns nil and a reason', function()
    local engine = fake_engine({sidecar = {}, fail = true})
    local ok, reason = place.place(ENTRY, POS, 180, MODPATH, engine)
    assert(ok == nil and reason == 'schematic placement failed')
end)

test('entries without a data file place with no metadata', function()
    local engine, st = fake_engine({})
    local ok = place.place({id = 'bare', path = 'schematics/test.mts'}, POS, 270, MODPATH, engine)
    assert(ok == true)
    assert(next(st.metas) == nil)
    assert(st.placed.sidecar_path == nil)
end)

test('chests get their lists ensured, not on_construct; workshop nodes get on_construct (#213)', function()
    local size = {x = 4, y = 1, z = 1}
    local schem = {size = size, data = {
        {name = 'mcl_chests:chest_small', param2 = 0},
        {name = 'mcl_fences:fence_gate', param2 = 0},
        {name = 'mcl_grindstone:grindstone', param2 = 0},
        {name = 'mcl_itemframes:plate', param2 = 0},
    }}
    local engine, st = fake_engine({sidecar = {}, schematic = schem})
    local names = {'mcl_fences:fence_gate', 'mcl_grindstone:grindstone', 'mcl_itemframes:plate', 'mcl_chests:chest_small'}
    for _, name in ipairs(names) do
        engine.registered_nodes[name] = {on_construct = function(p) st.constructed[#st.constructed + 1] = name .. ' ' .. p.x end}
    end
    -- A chest that already has a larger main list keeps it; the missing input list is added.
    st.metas['10,5,20'] = {fields = {}, inv = {main = {size = 30}}}
    local ok = place.place({id = 'shop', path = 'schematics/test.mts'}, POS, 0, MODPATH, engine)
    assert(ok == true)
    local chest = st.metas['10,5,20'].inv
    assert(chest.main.size == 30, 'main kept at ' .. chest.main.size)
    assert(chest.input.size == 1, 'input ensured')
    assert(st.metas['10,5,20'].inv.main.items == nil, 'no items written')
    local got = table.concat(st.constructed, ' | ')
    assert(got == 'mcl_fences:fence_gate 11 | mcl_grindstone:grindstone 12 | mcl_itemframes:plate 13', got)
end)

test('chest entities are refreshed only for chests with the chest_entity group (#213)', function()
    local schem = {size = {x = 3, y = 1, z = 1}, data = {
        {name = 'mcl_chests:chest_small', param2 = 2},
        {name = 'mcl_chests:chest_right', param2 = 2},
        {name = 'mcl_core:stone', param2 = 0},
    }}
    local engine = fake_engine({sidecar = {}, schematic = schem})
    local refreshed = {}
    engine.refresh_chest = function(p, node) refreshed[#refreshed + 1] = p.x .. ' ' .. node.name .. ' ' .. node.param2 end
    local ok = place.place({id = 'shop', path = 'schematics/test.mts'}, POS, 0, MODPATH, engine)
    assert(ok == true)
    assert(#refreshed == 1 and refreshed[1] == '10 mcl_chests:chest_small 2', table.concat(refreshed, ' | '))
    -- Without the engine hook, placement still works.
    local engine2 = fake_engine({sidecar = {}, schematic = schem})
    assert(place.place({id = 'shop', path = 'schematics/test.mts'}, POS, 0, MODPATH, engine2) == true)
end)

print('roadside_place: ' .. count .. ' tests passed')
