-- Roadside service smoke test (#197). Coordinates: x east, y up, z north.
-- A cobble road along x at y 0 on flat ground. The real service, store, siting, Living Villages
-- terraform and placer run against a hand-made segment record; road_columns, the segment record
-- and the settlement query are scripted. Results go to ROADSIDE_SERVICE_* log lines.
local modpath = core.get_modpath(core.get_current_modname())
local function load(path) return dofile(modpath .. '/' .. path) end
local sites, place, store_mod = load('src/roadside_sites.lua'), load('src/roadside_place.lua'), load('src/roadside_store.lua')
local catalog_mod, service_mod, jobs_mod = load('src/roadside_catalog.lua'), load('src/roadside_service.lua'), load('src/jobs.lua')
local surface = load('src/surface.lua')
local residents_mod = load('src/roadside_residents.lua')

local function log(tag, data)
    core.log('action', 'ROADSIDE_SERVICE_' .. tag .. ' ' .. (type(data) == 'string' and data or core.serialize(data)))
end
local function die(msg) core.log('error', 'ROADSIDE_SERVICE_FAIL ' .. tostring(msg)); core.request_shutdown('fail', false, 0) end

local mod_storage = core.get_mod_storage() -- only available while the mod loads
local ROAD = {x0 = 0, x1 = 100, z0 = -1, z1 = 1}
local MIN, MAX = {x = -10, y = -10, z = -30}, {x = 110, y = 20, z = 30}

local function snapshot()
    local t = {}
    for z = ROAD.z0, ROAD.z1 do for x = ROAD.x0, ROAD.x1 do for y = -6, 6 do
        local n = core.get_node({x = x, y = y, z = z}); t[#t + 1] = n.name .. '/' .. n.param2
    end end end
    return table.concat(t, ';')
end

local function run()
    -- Road: cobble replaces the grass row.
    for z = ROAD.z0, ROAD.z1 do for x = ROAD.x0, ROAD.x1 do
        core.set_node({x = x, y = 0, z = z}, {name = 'mcl_core:cobble'})
        for y = 1, 6 do core.set_node({x = x, y = y, z = z}, {name = 'air'}) end
    end end
    local before = snapshot()
    local entries = catalog_mod.load(load('schematics/roadside/catalog.lua'), {
        exists = function(path) local f = io.open(modpath .. '/' .. path, 'rb'); if f then f:close() return true end return false end,
        sidecar = function(path) return dofile(modpath .. '/' .. path) end,
        registered = function(name) return core.registered_nodes[name] ~= nil end, log = function(m) log('CATALOG', m) end})
    -- Only the hut, so the check below knows the entrance.
    local hut = {}
    for _, e in ipairs(entries) do if e.id == 'hut' then hut[1] = e end end
    if #hut == 0 then return die('no hut in catalog') end
    local store = store_mod.new({storage = {get = function(k) local v = mod_storage:get_string(k); if v == '' then return nil end return v end,
        set = function(k, v) mod_storage:set_string(k, v) end}, serialize = core.serialize, deserialize = core.deserialize})
    local svc = service_mod.new({catalog = hut, sites = sites, store = store, place = place, modpath = modpath,
        terrain = living_villages.terrain, jobs = jobs_mod.new(),
        load_record = function() return {centerline = {{x = 0, y = 0, z = 0}, {x = 100, y = 0, z = 0}}} end,
        road_columns = function(rect)
            local out = {}
            for x = math.max(rect.x1, ROAD.x0), math.min(rect.x2, ROAD.x1) do for z = ROAD.z0, ROAD.z1 do
                if z >= rect.z1 and z <= rect.z2 then out[#out + 1] = {x = x, y = 0, z = z, kind = 'road'} end
            end end
            return out
        end,
        settlements_nearby = function() return false end, players = function() return {} end,
        emerge = function(minp, maxp, done)
            core.emerge_area(minp, maxp, function(_, _, remaining) if remaining == 0 then done() end end)
        end,
        get_node = core.get_node, is_protected = function() return false end, classify = surface.classify,
        after = core.after, log = function(level, msg) log('LOG', level .. ' ' .. msg) end,
        residents = function(beds) return residents_mod.spawn(beds, {registered_entities = core.registered_entities,
            add_entity = core.add_entity, get_meta = core.get_meta}) end,
        place_engine = {read_schematic = function(p) return core.read_schematic(p, {}) end,
            load_sidecar = function(p) return dofile(p) end, place_schematic = core.place_schematic,
            get_node = core.get_node, swap_node = core.swap_node, get_meta = core.get_meta,
            get_item_group = core.get_item_group, registered_nodes = core.registered_nodes}})
    if not svc.enqueue('trial-road', 'trial:1') then return die('enqueue refused') end
    local waited = 0
    local function poll()
        waited = waited + 1
        if svc.pending() > 0 and waited < 240 then return core.after(1, poll) end
        local site = store:site('roadside:trial:1')
        if not site then return die('no site recorded') end
        local doors = core.find_nodes_in_area({x = site.rect.x1, y = -2, z = site.rect.z1}, {x = site.rect.x2, y = 12, z = site.rect.z2}, {'group:door'})
        local door
        for _, p in ipairs(doors) do if core.get_node(p).name:find('_b_') then door = p end end
        local same = snapshot() == before
        -- The door lies on the road side of the footprint centre.
        local centre = (site.rect.z1 + site.rect.z2) / 2
        local toward = door and ((centre > 0 and door.z <= centre) or (centre < 0 and door.z >= centre)) or false
        -- The hut's bed bottom (#199): one mobs_mc:villager near it, claimed through the bed's meta.
        local bed
        local r = site.rect
        for x = r.x1, r.x2 do for y = -2, 12 do for z = r.z1, r.z2 do
            local p = {x = x, y = y, z = z}
            if core.get_node(p).name:find('^mcl_beds:bed_.+_bottom$') then bed = p end
        end end end
        local villagers = {}
        if bed then
            for _, obj in ipairs(core.get_objects_inside_radius(bed, 4)) do
                local ent = obj:get_luaentity()
                if ent and ent.name == 'mobs_mc:villager' then villagers[#villagers + 1] = ent end
            end
        end
        local claim = bed and core.get_meta(bed):get_string('villager') or ''
        local villager_ok = bed ~= nil and #villagers == 1 and claim ~= '' and claim == villagers[1]._id
        log('RESULT', {state = site.state, rect = site.rect, rotation = site.rotation, pos = site.pos, door = door,
            door_toward_road = toward, road_untouched = same, residents = site.residents, bed = bed,
            villagers = #villagers, bed_claimed = claim ~= '', villager_ok = villager_ok})
        if site.state ~= 'placed' or not door or not toward or not same then return die('check failed') end
        if not villager_ok or site.residents ~= 1 then return die('villager check failed') end
        log('DONE', 'ok')
        core.request_shutdown('done', false, 0)
    end
    core.after(2, poll)
end

core.register_on_mods_loaded(function()
    if not (living_villages and living_villages.terrain) then return die('living_villages.terrain missing') end
    if core.settings:get('roadside_trial_mode') == 'residents' then
        -- #218: three buildings, villagers and job claims over game days (residents.lua).
        return core.after(1, function()
            dofile(modpath .. '/residents.lua')({load = load, die = die, modpath = modpath, sites = sites, place = place, store = store_mod.new({
                storage = {get = function(k) local v = mod_storage:get_string(k); if v == '' then return nil end return v end,
                    set = function(k, v) mod_storage:set_string(k, v) end}, serialize = core.serialize, deserialize = core.deserialize}),
                catalog_mod = catalog_mod, service_mod = service_mod, jobs_mod = jobs_mod, surface = surface, residents_mod = residents_mod})
        end)
    end
    core.after(1, function()
        core.emerge_area(MIN, MAX, function(_, _, remaining)
            if remaining ~= 0 then return end
            local ok, err = xpcall(run, debug.traceback)
            if not ok then die(err) end
        end)
    end)
end)
