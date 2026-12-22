-- Roadside placer trial (#194, #217). Coordinates: x east, y up, z north.
-- Places every roadside catalog entry (hand-written and exported workshop) at four rotations
-- on flat ground (dirt below y 0, grass at y 0, air above). Checks the hut's door and floor
-- against the #194 table; every other door entry is checked against its rotated entrance,
-- and each entry also gets bed, chest, gate and unknown-node checks. The placer, catalog and
-- schematics are copies made by run.py, so engine mod security can read them.
-- Results go to ROADSIDE_PLACE_* log lines.

local modpath = core.get_modpath(core.get_current_modname())
local place = dofile(modpath .. '/src/roadside_place.lua')
local catalog = dofile(modpath .. '/schematics/roadside/catalog.lua')
for id, entry in pairs(dofile(modpath .. '/schematics/roadside/workshop/catalog.lua')) do
    assert(catalog[id] == nil, 'duplicate roadside id ' .. id)
    catalog[id] = entry
end

local ROTS = {0, 90, 180, 270}
-- Measured in #192 and listed in the #194 comment: door offset from the min corner,
-- door param2, and the face the entrance points to.
local EXPECT = {
    [0] = {x = 4, y = 2, z = 2, p2 = 2, face = '-Z'},
    [90] = {x = 2, y = 2, z = 4, p2 = 3, face = '-X'},
    [180] = {x = 4, y = 2, z = 5, p2 = 0, face = '+Z'},
    [270] = {x = 5, y = 2, z = 4, p2 = 1, face = '+X'},
}
-- Outward step for each entrance face.
local OUT = {['-Z'] = {0, 0, -1}, ['+Z'] = {0, 0, 1}, ['-X'] = {-1, 0, 0}, ['+X'] = {1, 0, 0}}
-- The canonical front (-Z) turned by each rotation, as in the #194 table. Used for doors;
-- the nearest edge is ambiguous for doors set well in from a corner.
local FRONT = {[0] = '-Z', [90] = '-X', [180] = '+Z', [270] = '+X'}
-- Slot k (rotation index) and entry index i give each placement its own space.
local PITCH = 40
local MIN, MAX = {x = -4, y = -2, z = -4}, {x = 150, y = 14, z = 200}

local engine = {
    read_schematic = function(path) return core.read_schematic(path, {}) end,
    load_sidecar = function(path) return dofile(path) end,
    place_schematic = core.place_schematic,
    get_node = core.get_node,
    swap_node = core.swap_node,
    get_meta = core.get_meta,
    get_item_group = core.get_item_group,
    registered_nodes = core.registered_nodes,
    -- Same wiring as init.lua: the chest is drawn by an entity that place_schematic does not spawn.
    refresh_chest = function(pos, node)
        local chests = rawget(_G, 'mcl_chests')
        if type(chests) == 'table' and chests.select_and_spawn_entity then chests.select_and_spawn_entity(pos, node) end
    end,
}

local function log(tag, data)
    core.log('action', 'ROADSIDE_PLACE_' .. tag .. ' ' .. (type(data) == 'string' and data or core.serialize(data)))
end
local function die(msg)
    core.log('error', 'ROADSIDE_PLACE_FAIL ' .. tostring(msg))
    core.request_shutdown('fail', false, 0)
end

local function build_ground(cb)
    core.emerge_area(MIN, MAX, function(_, _, remaining)
        if remaining ~= 0 then return end
        local vm = core.get_voxel_manip()
        local emin, emax = vm:read_from_map(MIN, MAX)
        local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax})
        local data = vm:get_data()
        local air = core.get_content_id('air')
        local dirt = core.get_content_id('mcl_core:dirt')
        local grass = core.get_content_id('mcl_core:dirt_with_grass')
        for z = MIN.z, MAX.z do for y = MIN.y, MAX.y do for x = MIN.x, MAX.x do
            local c = air
            if y < 0 then c = dirt elseif y == 0 then c = grass end
            data[area:index(x, y, z)] = c
        end end end
        vm:set_data(data); vm:write_to_map(true); vm:update_map()
        cb()
    end)
end

-- Non-air node count per layer of the box, bottom layer first.
local function census(box)
    local out = {}
    for y = box.min.y, box.max.y do
        local n = 0
        for x = box.min.x, box.max.x do for z = box.min.z, box.max.z do
            if core.get_node({x = x, y = y, z = z}).name ~= 'air' then n = n + 1 end
        end end
        out[#out + 1] = (y - box.min.y) .. ':' .. n
    end
    return table.concat(out, ' ')
end

-- Entrance facing: the footprint edge nearest the door.
local function facing(box, door)
    local sx, sz = box.max.x - box.min.x + 1, box.max.z - box.min.z + 1
    local dx, dz = door.x - box.min.x, door.z - box.min.z
    local dist = {['-Z'] = dz, ['+Z'] = sz - 1 - dz, ['-X'] = dx, ['+X'] = sx - 1 - dx}
    local best, bd = nil, math.huge
    for face, d in pairs(dist) do if d < bd then best, bd = face, d end end
    return best
end

local function check_hut(entry, rot, pos, box)
    local doors = core.find_nodes_in_area(box.min, box.max, {'group:door'})
    local door
    for _, p in ipairs(doors) do if core.get_node(p).name:find('_b_') then door = p end end
    if not door then return die(entry.id .. ' rot ' .. rot .. ': no bottom door in the box') end
    local want = EXPECT[rot]
    local got = core.get_node(door)
    local off = {x = door.x - pos.x, y = door.y - pos.y, z = door.z - pos.z}
    local face = facing(box, door)
    local floor = core.get_node({x = door.x, y = pos.y + 1, z = door.z}).name
    local ok = off.x == want.x and off.y == want.y and off.z == want.z and got.param2 == want.p2 and face == want.face
    log('ROTATION', {id = entry.id, rot = rot, ok = ok, door_offset = off, door_param2 = got.param2,
        door_node = got.name, facing = face, expected_facing = want.face,
        floor_under_door = floor, door_column = {
            core.get_node({x = door.x, y = pos.y, z = door.z}).name,
            core.get_node({x = door.x, y = pos.y + 1, z = door.z}).name,
            core.get_node({x = door.x, y = pos.y + 2, z = door.z}).name,
        }, census = census(box)})
    if floor == 'air' then return die(entry.id .. ' rot ' .. rot .. ': no floor under the door') end
    return ok
end

-- Door from the catalog entrance: rotated offset, bottom and top halves, solid floor under it,
-- and clear air on the outside of the nearest face (the way in).
local function check_door(entry, rot, pos, box)
    local r = place.rotate_offset(entry.size, entry.entrance, rot)
    local door = {x = pos.x + r.x, y = pos.y + r.y, z = pos.z + r.z}
    local bottom = core.get_node(door)
    local top = core.get_node({x = door.x, y = door.y + 1, z = door.z}).name
    local floor = core.get_node({x = door.x, y = door.y - 1, z = door.z}).name
    local face = FRONT[rot]
    local o = OUT[face]
    local outside = {x = door.x + o[1], y = door.y, z = door.z + o[3]}
    local out_low = core.get_node(outside).name
    local out_high = core.get_node({x = outside.x, y = outside.y + 1, z = outside.z}).name
    local ok = bottom.name:find('_door_b_') ~= nil and top:find('_door_t_') ~= nil and floor ~= 'air'
        and out_low == 'air' and out_high == 'air'
    log('DOOR', {id = entry.id, rot = rot, ok = ok, door_offset = r, door_node = bottom.name,
        door_param2 = bottom.param2, top = top, floor = floor, facing = face,
        outside = {out_low, out_high}})
    return ok
end

-- Resident bed offsets must each be a bed bottom in the placed structure.
local function check_beds(entry, rot, pos)
    local ok = true
    for _, o in ipairs(entry.resident_beds or {}) do
        local r = place.rotate_offset(entry.size, o, rot)
        local name = core.get_node({x = pos.x + r.x, y = pos.y + r.y, z = pos.z + r.z}).name
        if not name:find('^mcl_beds:bed_.+_bottom$') then ok = false end
        log('BED', {id = entry.id, rot = rot, offset = r, node = name, ok = name:find('_bottom$') ~= nil})
    end
    return ok
end

-- Every chest node has its visible chest entity.
local function check_chests(entry, rot, box)
    local ok = true
    for _, p in ipairs(core.find_nodes_in_area(box.min, box.max, {'group:chest_entity'})) do
        local found = false
        for _, obj in ipairs(core.get_objects_inside_radius(p, 1)) do
            local e = obj:get_luaentity()
            if e and tostring(e.name):find('chest') then found = true end
        end
        if not found then ok = false end
        log('CHEST', {id = entry.id, rot = rot, pos = p, entity = found})
    end
    return ok
end

-- Each fence gate toggles open and back to its original node name.
local function check_gates(entry, rot, box)
    local ok = true
    for _, p in ipairs(core.find_nodes_in_area(box.min, box.max, {'group:fence_gate'})) do
        local before = core.get_node(p).name
        local def = core.registered_nodes[before]
        if not def or not def.on_rightclick then ok = false
        else
            def.on_rightclick(p, core.get_node(p), nil)
            local mid = core.get_node(p).name
            local def2 = core.registered_nodes[mid]
            if not def2 or not def2.on_rightclick then ok = false
            else
                def2.on_rightclick(p, core.get_node(p), nil)
            end
            local after = core.get_node(p).name
            if mid == before or after ~= before then ok = false end
            log('GATE', {id = entry.id, rot = rot, pos = p, before = before, open = mid, after = after})
        end
    end
    return ok
end

-- Every node in the box must be a registered node (air included).
local function check_known(entry, rot, box)
    local unknown = {}
    for z = box.min.z, box.max.z do for y = box.min.y, box.max.y do for x = box.min.x, box.max.x do
        local name = core.get_node({x = x, y = y, z = z}).name
        if name ~= 'air' and not core.registered_nodes[name] then unknown[name] = true end
    end end end
    local list = {}
    for name in pairs(unknown) do list[#list + 1] = name end
    log('KNOWN', {id = entry.id, rot = rot, unknown = list})
    return #list == 0
end

local function run()
    local ids = {}
    for id in pairs(catalog) do ids[#ids + 1] = id end
    table.sort(ids)
    local all_ok = true
    for i, id in ipairs(ids) do
        local entry = catalog[id]
        entry.id = entry.id or id
        for k, rot in ipairs(ROTS) do
            local pos = {x = PITCH * (k - 1), y = 0, z = PITCH * (i - 1)}
            local ok, res = place.place(entry, pos, rot, modpath, engine)
            if not ok then return die(id .. ' rot ' .. rot .. ': ' .. tostring(res)) end
            log('PLACED', {id = id, rot = rot, pos = pos, box = res.box, beds = #res.beds})
            if entry.entrance_kind == 'door' then
                local door_ok
                if id == 'hut' then door_ok = check_hut(entry, rot, pos, res.box)
                else door_ok = check_door(entry, rot, pos, res.box) end
                if not door_ok then all_ok = false end
            end
            if not check_beds(entry, rot, pos) then all_ok = false end
            if not check_chests(entry, rot, res.box) then all_ok = false end
            if not check_gates(entry, rot, res.box) then all_ok = false end
            if not check_known(entry, rot, res.box) then all_ok = false end
        end
    end
    log('DONE', {all_ok = all_ok})
    core.request_shutdown('done', false, 0)
end

core.register_on_mods_loaded(function()
    core.after(1, function()
        local ok, err = xpcall(function() build_ground(run) end, debug.traceback)
        if not ok then die(err) end
    end)
end)
