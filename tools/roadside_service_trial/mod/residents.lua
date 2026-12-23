-- Residents check (#218): a real engine look at who lives in the workshop buildings.
-- Three scripted roads 300 nodes apart (z 0, 300, 600) each get one forced catalog entry through the real service;
-- then game time runs for DAYS days and villagers, bed meta and job claims are sampled. Results go to
-- ROADSIDE_RES_* log lines. Nothing here judges pass/fail except for the final summary line; the evidence is
-- the point. Called from init.lua with the pieces it has already loaded.
return function(m)
    local core = core
    local DAYS = tonumber(core.settings:get('roadside_trial_days')) or 3
    local SCENARIOS = {{id = 'inn', z = 0}, {id = 'wayside_hut', z = 300}, {id = 'garrison_tower', z = 600}}
    -- VoxeLibre suspends every mob with no player in range (mcl_mobs physics.lua check_suspend), and a headless
    -- server has none. Pretend one is always near so the villagers run their normal behaviour.
    mcl_mobs.mob_class.player_in_active_range = function() return true end
    local function log(tag, data) core.log('action', 'ROADSIDE_RES_' .. tag .. ' ' .. (type(data) == 'string' and data or core.serialize(data))) end
    local function now() return core.get_day_count() + core.get_timeofday() end

    local function build_road(s)
        for z = s.z - 1, s.z + 1 do for x = 0, 100 do
            core.set_node({x = x, y = 0, z = z}, {name = 'mcl_core:cobble'})
            for y = 1, 6 do core.set_node({x = x, y = y, z = z}, {name = 'air'}) end
        end end
        -- Keep the area active so entities step without a player.
        for bx = -1, 7 do for bz = math.floor((s.z - 48) / 16), math.floor((s.z + 48) / 16) do for by = -1, 1 do
            core.forceload_block({x = bx * 16, y = by * 16, z = bz * 16}, true)
        end end end
    end

    local function service_for(s, entry)
        return m.service_mod.new({catalog = {entry}, sites = m.sites, store = m.store, place = m.place, modpath = m.modpath,
            terrain = living_villages.terrain, jobs = m.jobs_mod.new(), spacing_min = 0, spacing_max = 0,
            load_record = function() return {centerline = {{x = 0, y = 0, z = s.z}, {x = 100, y = 0, z = s.z}}} end,
            road_columns = function(rect)
                local out = {}
                for x = math.max(rect.x1, 0), math.min(rect.x2, 100) do for z = s.z - 1, s.z + 1 do
                    if z >= rect.z1 and z <= rect.z2 then out[#out + 1] = {x = x, y = 0, z = z, kind = 'road'} end
                end end
                return out
            end,
            settlements_nearby = function() return false end, players = function() return {} end,
            emerge = function(minp, maxp, done)
                core.emerge_area(minp, maxp, function(_, _, remaining) if remaining == 0 then done() end end)
            end,
            get_node = core.get_node, is_protected = function() return false end, classify = m.surface.classify,
            after = core.after, log = function(level, msg) log('LOG', s.id .. ' ' .. level .. ' ' .. msg) end,
            residents = function(beds, staffed) return m.residents_mod.spawn(beds, {registered_entities = core.registered_entities,
                add_entity = core.add_entity, get_meta = core.get_meta}, staffed) end,
            place_engine = {read_schematic = function(p) return core.read_schematic(p, {}) end,
                load_sidecar = function(p) return dofile(p) end, place_schematic = core.place_schematic,
                get_node = core.get_node, swap_node = core.swap_node, get_meta = core.get_meta,
                get_item_group = core.get_item_group, registered_nodes = core.registered_nodes}})
    end

    local function find_all(rect, pattern)
        local out = {}
        for x = rect.x1, rect.x2 do for y = -2, 14 do for z = rect.z1, rect.z2 do
            local p = {x = x, y = y, z = z}
            if core.get_node(p).name:find(pattern) then out[#out + 1] = p end
        end end end
        return out
    end

    local function snapshot(s)
        local r = s.site.rect
        local snap = {t = now(), beds = {}, jukebox = {}, fletch = {}, villagers = {}}
        for _, p in ipairs(s.beds) do snap.beds[#snap.beds + 1] = core.get_meta(p):get_string('villager') end
        for _, p in ipairs(s.jukeboxes) do snap.jukebox[#snap.jukebox + 1] = core.get_meta(p):get_string('villager') end
        for _, p in ipairs(s.fletch) do snap.fletch[#snap.fletch + 1] = core.get_meta(p):get_string('villager') end
        local centre = {x = (r.x1 + r.x2) / 2, y = 3, z = (r.z1 + r.z2) / 2}
        for _, obj in ipairs(core.get_objects_inside_radius(centre, 60)) do
            local e = obj:get_luaentity()
            if e and e.name == 'mobs_mc:villager' then
                snap.villagers[#snap.villagers + 1] = {id = e._id, prof = e._profession, child = e.child or false, keeper = e._villages_keeper or false,
                    jobsite = e._jobsite, bed = e._bed, pos = vector.round(obj:get_pos()), state = e.state, order = e.order,
                    kchk = e._villages_keeper_check, stage = e._villages_stage}
            elseif e and e.name == 'mobs_mc:iron_golem' then snap.golem = (snap.golem or 0) + 1 end
        end
        return snap
    end

    local function start()
        local fails = {}
        local function fail(msg) fails[#fails + 1] = msg; log('NOTE', 'FAIL ' .. msg) end
        local entries = m.catalog_mod.load(m.load('schematics/roadside/catalog.lua'), {
            exists = function(path) local f = io.open(m.modpath .. '/' .. path, 'rb'); if f then f:close() return true end return false end,
            sidecar = function(path) return dofile(m.modpath .. '/' .. path) end,
            registered = function(name) return core.registered_nodes[name] ~= nil end, log = function(msg) log('CATALOG', msg) end})
        local workshop = m.catalog_mod.load(m.load('schematics/roadside/workshop/catalog.lua'), {
            exists = function(path) local f = io.open(m.modpath .. '/' .. path, 'rb'); if f then f:close() return true end return false end,
            sidecar = function(path) return dofile(m.modpath .. '/' .. path) end,
            registered = function(name) return core.registered_nodes[name] ~= nil end, log = function(msg) log('CATALOG', msg) end})
        for _, e in ipairs(workshop) do entries[#entries + 1] = e end
        local by_id = {}
        for _, e in ipairs(entries) do by_id[e.id] = e end
        core.set_timeofday(0.2)
        for _, s in ipairs(SCENARIOS) do
            if not by_id[s.id] then return m.die('catalog lacks ' .. s.id) end
            build_road(s)
            s.entry = by_id[s.id]
            s.svc = service_for(s, s.entry)
            if not s.svc.enqueue('res-road-' .. s.id, 'res:' .. s.id) then return m.die('enqueue refused') end
        end
        local waited = 0
        local function placed()
            waited = waited + 1
            local pending = 0
            for _, s in ipairs(SCENARIOS) do pending = pending + s.svc.pending() end
            if pending > 0 and waited < 300 then return core.after(1, placed) end
            for _, s in ipairs(SCENARIOS) do
                s.site = m.store:site('roadside:res:' .. s.id)
                if not s.site or s.site.state ~= 'placed' then return m.die('not placed: ' .. s.id) end
                s.beds = find_all(s.site.rect, '^mcl_beds:bed_.+_bottom$')
                s.jukeboxes = find_all(s.site.rect, '^mcl_jukebox:jukebox$')
                s.fletch = find_all(s.site.rect, '^mcl_fletching_table:fletching_table$')
                log('PLACED', {id = s.id, rect = s.site.rect, residents = s.site.residents, beds = #s.beds, jukeboxes = #s.jukeboxes, fletching = #s.fletch})
                s.first = snapshot(s)
                log('START', {id = s.id, snap = s.first})
                s.history = {s.first}
            end
            local t0, last_report = now(), 0
            local function sample()
                local t = now() - t0
                for _, s in ipairs(SCENARIOS) do
                    local snap = snapshot(s)
                    s.history[#s.history + 1] = snap
                    -- Remember when each job node was first claimed, in game days since t0.
                    for _, kind in ipairs({'jukebox', 'fletch'}) do
                        for i, v in ipairs(snap[kind]) do
                            s['first_' .. kind] = s['first_' .. kind] or {}
                            if v ~= '' and not s['first_' .. kind][i] then s['first_' .. kind][i] = t; log('CLAIM', {id = s.id, kind = kind, days = t, by = v}) end
                        end
                    end
                end
                if t - last_report >= 0.25 then
                    last_report = t
                    for _, s in ipairs(SCENARIOS) do log('SAMPLE', {id = s.id, days = t, snap = s.history[#s.history]}) end
                end
                if t < DAYS then return core.after(5, sample) end
                -- Final judgement.
                local function count_adults(snap) local n = 0 for _, v in ipairs(snap.villagers) do if not v.child then n = n + 1 end end return n end
                for _, s in ipairs(SCENARIOS) do
                    local last = s.history[#s.history]
                    log('FINAL', {id = s.id, snap = last, first_jukebox = s.first_jukebox, first_fletch = s.first_fletch})
                    local guests, claimed = 0, 0
                    for _, v in ipairs(last.beds) do if v == 'country_roads:guest' then guests = guests + 1 elseif v ~= '' then claimed = claimed + 1 end end
                    local expects = {inn = {adults = 1, guests = (#s.beds) - 1}, wayside_hut = {adults = 0, guests = #s.beds},
                        garrison_tower = {adults = 3, guests = #s.beds - 3}}
                    local expect = expects[s.id]
                    if #last.villagers ~= expect.adults then fail(s.id .. ': villagers ' .. #last.villagers .. ' want ' .. expect.adults) end
                    if guests ~= expect.guests then fail(s.id .. ': guest beds ' .. guests .. ' want ' .. expect.guests) end
                    if claimed ~= expect.adults then fail(s.id .. ': villager-claimed beds ' .. claimed .. ' want ' .. expect.adults) end
                    local nj = 0 for _ in pairs(s.first_jukebox or {}) do nj = nj + 1 end
                    local nf = 0 for _ in pairs(s.first_fletch or {}) do nf = nf + 1 end
                    if s.id == 'inn' and (nj ~= 1 or s.first_jukebox[1] > 1) then fail('inn: jukebox not claimed within a day') end
                    if s.id == 'garrison_tower' and (nj ~= 1 or nf ~= 1) then fail('tower: jukebox/fletching claims ' .. nj .. '/' .. nf) end
                end
                log('SUMMARY', {fails = fails})
                -- The evidence is in the log; a failed expectation still exits normally so the run keeps its output.
                log('DONE', #fails == 0 and 'ok' or 'expectations not met')
                core.request_shutdown('done', false, 0)
            end
            core.after(5, sample)
        end
        core.after(2, placed)
    end

    local MIN, MAX = {x = -10, y = -10, z = -40}, {x = 110, y = 20, z = 640}
    core.emerge_area(MIN, MAX, function(_, _, remaining)
        if remaining ~= 0 then return end
        local ok, err = xpcall(start, debug.traceback)
        if not ok then m.die(err) end
    end)
end
