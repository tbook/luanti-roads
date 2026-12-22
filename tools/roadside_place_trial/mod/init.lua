-- Roadside placer trial (#194). Coordinates: x east, y up, z north.
-- Places every roadside catalog entry at four rotations on flat ground (dirt below y 0,
-- grass at y 0, air above) and checks the hut's door and floor. The placer, catalog and
-- schematics are copies made by run.py, so engine mod security can read them.
-- Results go to ROADSIDE_PLACE_* log lines.

local modpath = core.get_modpath(core.get_current_modname())
local place = dofile(modpath .. '/src/roadside_place.lua')
local catalog = dofile(modpath .. '/schematics/roadside/catalog.lua')

local ROTS = {0, 90, 180, 270}
-- Measured in #192 and listed in the #194 comment: door offset from the min corner,
-- door param2, and the face the entrance points to.
local EXPECT = {
    [0] = {x = 4, y = 2, z = 2, p2 = 2, face = '-Z'},
    [90] = {x = 2, y = 2, z = 4, p2 = 3, face = '-X'},
    [180] = {x = 4, y = 2, z = 5, p2 = 0, face = '+Z'},
    [270] = {x = 5, y = 2, z = 4, p2 = 1, face = '+X'},
}
-- Slot k (rotation index) and entry index i give each placement its own space.
local PITCH = 40
local MIN, MAX = {x = -4, y = -2, z = -4}, {x = 150, y = 14, z = 90}

local engine = {
    read_schematic = function(path) return core.read_schematic(path, {}) end,
    load_sidecar = function(path) return dofile(path) end,
    place_schematic = core.place_schematic,
    get_node = core.get_node,
    swap_node = core.swap_node,
    get_meta = core.get_meta,
    get_item_group = core.get_item_group,
    registered_nodes = core.registered_nodes,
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

local function run()
    local ids = {}
    for id in pairs(catalog) do ids[#ids + 1] = id end
    table.sort(ids)
    local all_ok = true
    for i, id in ipairs(ids) do
        local entry = catalog[id]
        for k, rot in ipairs(ROTS) do
            local pos = {x = PITCH * (k - 1), y = 0, z = PITCH * (i - 1)}
            local ok, res = place.place(entry, pos, rot, modpath, engine)
            if not ok then return die(id .. ' rot ' .. rot .. ': ' .. tostring(res)) end
            log('PLACED', {id = id, rot = rot, pos = pos, box = res.box, beds = #res.beds})
            if entry.entrance_kind == 'door' then
                if not check_hut(entry, rot, pos, res.box) then all_ok = false end
            end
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
