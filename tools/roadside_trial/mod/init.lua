-- Roadside terraform trial (#192). Coordinates: x east, y up, z north.
-- Four bands (flat/sloped ground x unprotected/protected), each with road strips of seven
-- kinds. A pad is terraformed 5 nodes from the road at each strip; road columns are
-- snapshotted (name + param2) before and after. A fifth band places the Towns hut at four
-- rotations. Results go to ROADSIDE_TRIAL_* log lines.

-- Placeholders, one block.
local C = {
    SECTION_PITCH = 30,      -- x distance between strips
    SECTION_LEN = 20,        -- strip length along x
    ROAD_WIDTH = 3,          -- road z = b .. b+2
    SETBACKS = {5, 3, 1},    -- free nodes between road edge and building footprint (5 is the design value)
    BAND_PITCH = 80,         -- z distance between bands
    MARGIN = 1,              -- protected rectangle margin
    HUT = {x = 9, y = 9, z = 8},
    SNAP_Y = {-6, 6},
}
local KINDS = {'cobble', 'slab', 'stair', 'mud_brick', 'bridge', 'marker'}
-- Section k: road kind and building setback.
local SECTIONS = {}
for _, sb in ipairs(C.SETBACKS) do for _, kind in ipairs(KINDS) do SECTIONS[#SECTIONS + 1] = {kind = kind, setback = sb} end end
local BANDS = {
    {name = 'flat_unprotected', b = 0,   slope = false, protect = false},
    {name = 'flat_protected',   b = 80,  slope = false, protect = true},
    {name = 'slope_unprotected', b = 160, slope = true, protect = false},
    {name = 'slope_protected',  b = 240, slope = true,  protect = true},
}
local ROT_B = 330
local SCHEMATIC = core.settings:get('roadside_trial_schematic')
local terrain = living_villages and living_villages.terrain

local function log(tag, data)
    core.log('action', 'ROADSIDE_TRIAL_' .. tag .. ' ' .. (type(data) == 'string' and data or core.serialize(data)))
end
local function die(msg) core.log('error', 'ROADSIDE_TRIAL_FAIL ' .. tostring(msg)); core.request_shutdown('fail', false, 0) end

local function ground_y(band, z)
    if not band.slope or z <= band.b + 2 then return 0 end
    return math.floor((z - band.b + 1) / 3)
end

local function build_world()
    local x0, x1, z0, z1 = -8, #SECTIONS * C.SECTION_PITCH + 30, -8, ROT_B + 40
    local vm = core.get_voxel_manip()
    local emin, emax = vm:read_from_map({x = x0, y = -8, z = z0}, {x = x1, y = 40, z = z1})
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax})
    local data = vm:get_data()
    local id = core.get_content_id
    local stone, dirt, grass, air = id('mcl_core:stone'), id('mcl_core:dirt'), id('mcl_core:dirt_with_grass'), id('air')
    local water = id('mcl_core:water_source')
    local function set(x, y, z, c) data[area:index(x, y, z)] = c end
    for z = z0, z1 do
        local band
        for _, bd in ipairs(BANDS) do if z >= bd.b - 10 and z < bd.b + C.BAND_PITCH - 10 then band = bd end end
        local g = band and ground_y(band, z) or 0
        for x = x0, x1 do for y = -8, 40 do
            set(x, y, z, y > g and air or (y == g and grass or (y >= g - 3 and dirt or stone)))
        end end
    end
    -- Strips.
    for _, band in ipairs(BANDS) do
        for k, sec in ipairs(SECTIONS) do
            local kind = sec.kind
            local sx = (k - 1) * C.SECTION_PITCH
            for x = sx, sx + C.SECTION_LEN - 1 do
                if kind == 'bridge' then
                    for z = band.b - 2, band.b + 4 do for y = -4, 0 do set(x, y, z, y <= -1 and water or air) end end
                end
                for z = band.b, band.b + C.ROAD_WIDTH - 1 do
                    local name = 'mcl_core:cobble'
                    if kind == 'mud_brick' then name = 'mcl_mud:mud_bricks'
                    elseif kind == 'bridge' then name = 'mcl_core:wood' end
                    set(x, 0, z, id(name))
                end
            end
        end
    end
    vm:set_data(data); vm:write_to_map(); vm:update_map()
    if core.fix_light then core.fix_light({x = x0, y = -8, z = z0}, {x = x1, y = 40, z = z1}) end
    -- Nodes needing param2 or shape are set through the API afterwards.
    for _, band in ipairs(BANDS) do
        for k, sec in ipairs(SECTIONS) do
            local kind = sec.kind
            local sx = (k - 1) * C.SECTION_PITCH
            for x = sx, sx + C.SECTION_LEN - 1 do
                for z = band.b, band.b + C.ROAD_WIDTH - 1 do
                    if kind == 'slab' then core.set_node({x = x, y = 0, z = z}, {name = 'mcl_stairs:slab_cobble'})
                    elseif kind == 'stair' then
                        core.set_node({x = x, y = 0, z = z}, {name = 'mcl_stairs:stair_cobble', param2 = (x + z) % 4})
                    end
                end
                if kind == 'marker' and x == sx + 10 then
                    core.set_node({x = x, y = 1, z = band.b - 1}, {name = 'mcl_walls:cobble'})
                end
            end
        end
    end
end

-- Snapshot of the road strip box (road rows plus the marker row), as one string and a table.
local function strip_box(band, k, kind)
    local sx = (k - 1) * C.SECTION_PITCH
    local zmin = kind == 'marker' and band.b - 1 or band.b
    return {x0 = sx, x1 = sx + C.SECTION_LEN - 1, z0 = zmin, z1 = band.b + C.ROAD_WIDTH - 1}
end
local function snapshot(box)
    local t = {}
    for z = box.z0, box.z1 do for x = box.x0, box.x1 do for y = C.SNAP_Y[1], C.SNAP_Y[2] do
        local n = core.get_node({x = x, y = y, z = z})
        t[#t + 1] = n.name .. '/' .. n.param2
    end end end
    return t
end
local function diff(a, b)
    local changed, summary = 0, {}
    for i = 1, #a do if a[i] ~= b[i] then
        changed = changed + 1
        local key = a[i] .. ' -> ' .. b[i]
        summary[key] = (summary[key] or 0) + 1
    end end
    return changed, summary
end

local function emerge(minp, maxp, cb)
    core.emerge_area(minp, maxp, function(_, _, remaining) if remaining == 0 then cb() end end)
end

local function pad_job(band, k, sec, done)
    local kind = sec.kind
    local box = strip_box(band, k, kind)
    local px = box.x0 + 5
    local pz = band.b + C.ROAD_WIDTH + sec.setback   -- footprint min z
    local gy = ground_y(band, pz + 4)
    local plan = {{name = 'small_house', pos = {x = px, y = gy, z = pz}, rotat = '0',
        surface_mat = 'mcl_core:dirt_with_grass'}}
    local schematics = {{name = 'small_house', hwidth = C.HUT.x, hdepth = C.HUT.z, hheight = C.HUT.y}}
    local protected
    if band.protect then
        protected = {}
        for z = box.z0, box.z1 do protected[#protected + 1] = {x0 = box.x0, z0 = z, x1 = box.x1, z1 = z, margin = C.MARGIN} end
    end
    local options = {protected = protected}
    local t0 = core.get_us_time()
    local volume, why = terrain.volume(plan, schematics, options)
    if not volume then die('volume ' .. tostring(why)) return end
    local t_vol = core.get_us_time() - t0
    local before = snapshot(box)
    local t1 = core.get_us_time()
    emerge(volume.minp, volume.maxp, function()
        local t_emerge = core.get_us_time() - t1
        local t2 = core.get_us_time()
        local ok, stats = terrain.terraform(plan, nil, {schematic_table = schematics, protected = protected})
        local t_terraform = core.get_us_time() - t2
        local after = snapshot(box)
        local changed, summary = diff(before, after)
        local s = type(stats) == 'table' and stats or {}
        log('PAD', {band = band.name, kind = kind, setback = sec.setback, ok = ok, why = (not ok) and tostring(stats) or nil,
            pad_y = gy, changed_road_nodes = changed, change_summary = summary, identical = changed == 0,
            volume = volume, timing_ms = {volume = t_vol / 1000, emerge = t_emerge / 1000, terraform = t_terraform / 1000},
            stats = {changed = s.changed, cut = s.cut, filled = s.filled, written = s.written, unloaded = s.unloaded_blocks}})
        done()
    end)
end

local function rotation_trial(done)
    local size = {x = C.HUT.x, y = C.HUT.y, z = C.HUT.z}
    local k = 0
    local function step()
        if k > 3 then return done() end
        local rot = k * 90
        local pos = {x = k * 30, y = 0, z = ROT_B}
        k = k + 1
        local sx, sz = size.x, size.z
        if rot == 90 or rot == 270 then sx, sz = sz, sx end
        emerge(pos, {x = pos.x + 12, y = pos.y + 12, z = pos.z + 12}, function()
            local t0 = core.get_us_time()
            local ok = core.place_schematic(pos, SCHEMATIC, tostring(rot), nil, true)
            local ms = (core.get_us_time() - t0) / 1000
            local doors = core.find_nodes_in_area(pos, {x = pos.x + 11, y = pos.y + 11, z = pos.z + 11}, {'group:door'})
            local door
            for _, p in ipairs(doors) do if core.get_node(p).name:find('_b_') then door = p end end
            local res = {rotation = rot, ok = ok, place_ms = ms, footprint = {x = sx, z = sz}}
            if door then
                local dx, dz = door.x - pos.x, door.z - pos.z
                local dist = {['-Z'] = dz, ['+Z'] = sz - 1 - dz, ['-X'] = dx, ['+X'] = sx - 1 - dx}
                local best, bd = nil, 99
                for face, d in pairs(dist) do if d < bd then best, bd = face, d end end
                res.door_offset = {x = dx, y = door.y - pos.y, z = dz}
                res.door_node = core.get_node(door)
                res.facing = best
                res.edge_distance = dist
            end
            log('ROTATION', res)
            step()
        end)
    end
    step()
end

local function run()
    if not (terrain and terrain.volume and terrain.terraform) then return die('living_villages.terrain missing') end
    local jobs = {}
    for _, band in ipairs(BANDS) do for k, sec in ipairs(SECTIONS) do jobs[#jobs + 1] = {band, k, sec} end end
    local i = 0
    local function nxt()
        i = i + 1
        if i > #jobs then return rotation_trial(function() log('DONE', 'ok'); core.request_shutdown('done', false, 0) end) end
        pad_job(jobs[i][1], jobs[i][2], jobs[i][3], nxt)
    end
    nxt()
end

core.register_on_mods_loaded(function()
    core.after(1, function()
        local ok, err = xpcall(function()
            emerge({x = -16, y = -16, z = -16}, {x = #SECTIONS * C.SECTION_PITCH + 40, y = 48, z = ROT_B + 48}, function()
                local ok2, err2 = xpcall(function() build_world(); log('WORLD', 'built'); run() end, debug.traceback)
                if not ok2 then die(err2) end
            end)
        end, debug.traceback)
        if not ok then die(err) end
    end)
end)
