-- Injected into a disposable copy of the growth trial's service.lua by run.py.
-- Cases: river and chasm (a growing road meets a gap, bridges it, then grows on
-- from the far bank) and probes (lava below a plank deck, daylight under leaves).
-- Coordinates are x east, y up, z north. Results go to BRIDGE_TRIAL_* log lines.

local function bridge_fill(a, b)
    -- Level natural ground: stone with a dirt top at y=0, air above. No gap yet.
    local vm = core.get_voxel_manip()
    local top = 256
    local emin, emax = vm:read_from_map(a, {x = b.x, y = top, z = b.z})
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax})
    local data = vm:get_data()
    local stone, dirt, air = core.get_content_id('mcl_core:stone'), core.get_content_id('mcl_core:dirt'), core.get_content_id('air')
    for z = a.z, b.z do for y = a.y, top do for x = a.x, b.x do
        data[area:index(x, y, z)] = y > 0 and air or (y == 0 and dirt or stone)
    end end end
    vm:set_data(data); vm:write_to_map(); vm:update_map()
    if core.fix_light then core.fix_light(a, {x = b.x, y = top, z = b.z}) end
end

-- Cut the gap into already-surveyed-free ground: columns x0..x1 over the whole z range.
local function bridge_carve(kind, x0, x1, a, b)
    local vm = core.get_voxel_manip()
    local top = 256
    local emin, emax = vm:read_from_map({x = x0, y = a.y, z = a.z}, {x = x1, y = top, z = b.z})
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax})
    local data = vm:get_data()
    local stone, water, air = core.get_content_id('mcl_core:stone'), core.get_content_id('mcl_core:water_source'), core.get_content_id('air')
    for z = a.z, b.z do for y = a.y, top do for x = x0, x1 do
        local id
        if kind == 'river' or kind == 'wide' or kind == 'ragged' or kind == 'lead' then
            id = y >= 0 and air or (y >= -4 and water or stone)   -- surface y=-1, bed y=-5
        else
            id = y >= -20 and air or stone                         -- dry chasm, floor y=-21
        end
        data[area:index(x, y, z)] = id
    end end end
    vm:set_data(data); vm:write_to_map(); vm:update_map()
    if core.fix_light then core.fix_light({x = x0, y = a.y, z = a.z}, {x = x1, y = top, z = b.z}) end
end

-- Heights of what a player can stand on (the growth trial's convention):
-- slab y, full cube or stair y+0.5. Wood planks are full cubes.
local FULL_ROAD = {['mcl_core:cobble']=true, ['mcl_core:mossycobble']=true, ['mcl_core:andesite_smooth']=true, ['mcl_core:stonebrick']=true}
local function stand_height(name, y)
    if name == 'mcl_stairs:slab_cobble' then return y end
    if FULL_ROAD[name] or name == 'mcl_stairs:stair_cobble' or name == 'mcl_core:wood' then return y + 0.5 end
end
-- Counts road surface nodes by name in a square around the seed endpoint (y-1..y+1).
local function census(E, r, label)
    local counts = {}
    for x = E.x - r, E.x + r do for z = E.z - r, E.z + r do for y = E.y - 1, E.y + 1 do
        local name = core.get_node({x = x, y = y, z = z}).name
        if FULL_ROAD[name] or name == 'mcl_stairs:slab_cobble' or name == 'mcl_stairs:stair_cobble' then counts[name] = (counts[name] or 0) + 1 end
    end end end
    core.log('action', 'BRIDGE_TRIAL_SURFACE ' .. label .. ' ' .. core.serialize(counts))
    return counts
end
local function standing(x, z, ymin, ymax)
    for y = ymax, ymin, -1 do
        local n = core.get_node({x = x, y = y, z = z})
        if n.name ~= 'air' then
            local h = stand_height(n.name, y)
            if not h then return nil end
            for dy = 1, 3 do
                if core.get_node({x = x, y = y + dy, z = z}).name ~= 'air' then return nil end
            end
            return h
        end
    end
end
-- Breadth-first walk over road/deck columns; a step may rise or fall at most
-- max_step (0.5 means no jump). Returns the "x:z" -> height map reached.
local function bridge_walk(sx, sz, box, max_step)
    core.load_area({x = box.x1, y = -8, z = box.z1}, {x = box.x2, y = 8, z = box.z2})
    local seen, queue = {}, {{x = sx, z = sz}}
    local first = standing(sx, sz, -4, 6)
    if not first then return seen end
    seen[sx .. ':' .. sz] = first
    local i = 1
    while i <= #queue do
        local p = queue[i]; i = i + 1
        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            local x, z = p.x + d[1], p.z + d[2]
            local id = x .. ':' .. z
            if not seen[id] and x >= box.x1 and x <= box.x2 and z >= box.z1 and z <= box.z2 then
                local here = standing(x, z, -4, 6)
                if here and math.abs(here - seen[p.x .. ':' .. p.z]) <= max_step then
                    seen[id] = here; queue[#queue + 1] = {x = x, z = z}
                end
            end
        end
    end
    return seen
end

local function bridge_probes(done)
    -- Lava below a plank deck. Deck y=6, a 3x3 plank deck over a 3x3 pit of lava
    -- sources whose top is d below the deck (d-1 air nodes between). Stone ring and
    -- floor stop the lava flowing. The blocks are forceloaded because ABMs only run
    -- in active blocks and the server has no player.
    local DECK = 6
    local depths = {1, 2, 3, 4}
    local groups = {}
    for i, d in ipairs(depths) do
        local cx, cz = 300 + (i - 1) * 12, 40
        local ly = DECK - d
        for x = cx - 2, cx + 2 do for z = cz - 2, cz + 2 do
            for y = ly - 1, ly do
                local inner = math.abs(x - cx) <= 1 and math.abs(z - cz) <= 1
                if y == ly - 1 then core.set_node({x = x, y = y, z = z}, {name = 'mcl_core:stone'})
                elseif inner then core.set_node({x = x, y = y, z = z}, {name = 'mcl_core:lava_source'})
                else core.set_node({x = x, y = y, z = z}, {name = 'mcl_core:stone'}) end
            end
        end end
        for x = cx - 1, cx + 1 do for z = cz - 1, cz + 1 do
            core.set_node({x = x, y = DECK, z = z}, {name = 'mcl_core:wood'})
        end end
        core.forceload_block({x = cx, y = DECK, z = cz}, true)
        groups[#groups + 1] = {d = d, cx = cx, cz = cz, fire_seen = 0, planks = 9}
    end
    -- Control with no lava at all, to make sure fire does not appear on its own.
    local control = {d = 'none', cx = 300 + 4 * 12, cz = 40, fire_seen = 0, planks = 9}
    for x = control.cx - 1, control.cx + 1 do for z = control.cz - 1, control.cz + 1 do
        core.set_node({x = x, y = DECK, z = z}, {name = 'mcl_core:wood'})
    end end
    core.forceload_block({x = control.cx, y = DECK, z = control.cz}, true)
    groups[#groups + 1] = control

    -- Daylight under leaves. Columns at z=20, tops probed at y=5 (deck_y+4 for a deck at y=1)
    -- and at y=31 (the survey window top). Leaves or trunk are placed at y=20.
    local light_cases = {{'open', nil}, {'leaves', 'mcl_core:leaves'}, {'trunk', 'mcl_core:tree'}}
    for i, c in ipairs(light_cases) do
        local x = 300 + (i - 1) * 12
        if c[2] then core.set_node({x = x, y = 20, z = 20}, {name = c[2]}) end
    end
    if core.fix_light then core.fix_light({x = 290, y = -32, z = 10}, {x = 350, y = 256, z = 50}) end
    for i, c in ipairs(light_cases) do
        local x = 300 + (i - 1) * 12
        local res = {}
        for _, y in ipairs({1, 5, 19, 21, 31}) do
            res[#res + 1] = y .. '=' .. tostring(core.get_natural_light({x = x, y = y, z = 20}, 0.5))
        end
        core.log('action', 'BRIDGE_TRIAL_LIGHT ' .. c[1] .. ' ' .. table.concat(res, ' '))
    end

    local duration, started = 240, core.get_us_time() / 1e6
    local function sample()
        local t = core.get_us_time() / 1e6 - started
        for _, g in ipairs(groups) do
            local fires = #core.find_nodes_in_area({x = g.cx - 4, y = 0, z = g.cz - 4}, {x = g.cx + 4, y = DECK + 6, z = g.cz + 4}, {'mcl_fire:fire', 'mcl_fire:eternal_fire'})
            local planks = #core.find_nodes_in_area({x = g.cx - 1, y = DECK, z = g.cz - 1}, {x = g.cx + 1, y = DECK, z = g.cz + 1}, {'mcl_core:wood'})
            if fires > 0 and g.fire_seen == 0 then g.first_fire_s = t end
            g.fire_seen = math.max(g.fire_seen, fires); g.planks = planks
        end
        if t < duration then return core.after(2, sample) end
        for _, g in ipairs(groups) do
            core.log('action', 'BRIDGE_TRIAL_LAVA ' .. core.serialize({depth_below_deck = g.d, max_fire_nodes = g.fire_seen,
                first_fire_s = g.first_fire_s, planks_left = g.planks, seconds = duration}))
        end
        core.log('action', 'BRIDGE_TRIAL_PASS probes')
        done()
    end
    core.after(2, sample)
end

local function bridge_one(done, mod_storage)
    local kind = core.settings:get('roads_trial_bridge_case')
    assert(kind == 'river' or kind == 'chasm' or kind == 'wide' or kind == 'probes' or kind == 'ragged' or kind == 'lead', 'invalid bridge case')
    bridge_fill(a, b)
    if kind == 'probes' then return bridge_probes(done) end
    local SPAN = (kind == 'river' or kind == 'ragged') and 6 or (kind == 'wide' and 20 or (kind == 'lead' and 8 or 9))
    local trap = {mod_storage = mod_storage}
    local counters = {surveys = 0, builds = 0, writes = 0}
    local s = services(trap, counters)
    check(s.outward:start({settlement_id = SID, exit_id = EXIT, requester = 'trial',
        policy = {version = 1, seed = 1}, candidates = {{x = 248, z = 0}}}))
    wait(function() return s.outward:status() == nil end, function()
        local source = check(s.outward:status(SID))
        assert(source.state == 'built' and source.writes == 'all', core.serialize(source.error))
        local road_id = 'growth:v1:' .. source.op_id
        assert(s.grow('adopt ' .. source.op_id):find('is adopted from outward operation', 1, true))
        local seed_status = check(s.service:status(road_id))
        local E = seed_status.endpoint
        census(E, 40, 'seed')
        local gx0, gx1 = E.x + 2, E.x + 1 + SPAN
        -- Row 1 (E.x+1) stays natural; the gap is rows 2..SPAN+1; the far bank follows.
        -- 'lead': the near bank runs on for two rows past the approach cap, so those rows are planked over.
        bridge_carve(kind, kind == 'lead' and gx0 + 2 or gx0, gx1, a, b)
        local plant_bottom, single_plant
        if kind == 'ragged' then
            -- Banks not square to the road: ground juts to deck level in a side lane at each end
            -- (near lane +1, far lane -1), a two-node plant stands under the deck, and a
            -- single plant stands under it too.
            local function ground(x, z)
                for y = -4, -1 do core.set_node({x = x, y = y, z = z}, {name = 'mcl_core:stone'}) end
                core.set_node({x = x, y = 0, z = z}, {name = 'mcl_core:dirt_with_grass'})
            end
            for _, x in ipairs({gx0, gx0 + 1}) do ground(x, 1) end
            for _, x in ipairs({gx1 - 1, gx1}) do ground(x, -1) end
            plant_bottom = {x = gx0 + 3, y = -1, z = 0}
            core.set_node(plant_bottom, {name = 'mcl_flowers:double_grass'})
            core.set_node({x = gx0 + 3, y = 0, z = 0}, {name = 'mcl_flowers:double_grass_top'})
            single_plant = {x = gx0 + 4, y = -1, z = 1}
            core.set_node(single_plant, {name = 'mcl_flowers:dandelion'})
        end
        core.log('action', 'BRIDGE_TRIAL_SETUP ' .. core.serialize({case = kind, endpoint = E, heading = seed_status.local_heading,
            gap_x = {gx0, gx1}, span = SPAN, seed_state = seed_status.state}))
        counters.builds, counters.writes, counters.surveys = 0, 0, 0
        local steps, max_step = 0, 0
        core.register_globalstep(function(dt) steps = steps + 1; if dt > max_step then max_step = dt end end)

        local function cycle(label, cont)
            local before_writes = counters.writes
            local started = core.get_us_time()
            assert(s.grow('extend ' .. road_id):find('Growth cycle', 1, true))
            wait(function() return s.service.active == nil end, function()
                local st = check(s.service:status(road_id))
                local report = {case = kind, cycle = label, state = st.state, revision = st.revision, endpoint = st.endpoint,
                    segments = st.segments, stop = st.stop, bridge = st.bridge, last_bridge = st.last_bridge,
                    dock = st.dock, used_expansions = st.budgets.used_expansions, writes = counters.writes - before_writes,
                    builds = counters.builds, surveys = counters.surveys, attempts = st.attempts,
                    elapsed_seconds = (core.get_us_time() - started) / 1e6, globalsteps = steps, max_globalstep_seconds = max_step}
                core.log('action', 'BRIDGE_TRIAL_CYCLE ' .. core.serialize(report))
                cont(st, report)
            end)
        end

        cycle(1, function(st1, r1)
            if kind == 'wide' then
                -- Negative case: a gap wider than MAX_SPAN must not be bridged.
                assert(not st1.last_bridge, 'a bridge crossed a gap wider than MAX_SPAN: ' .. core.serialize(r1))
                assert(st1.bridge and st1.bridge.ran and (st1.bridge.qualified or 0) == 0, 'bridge discovery should qualify nothing: ' .. core.serialize(r1))
                core.log('action', 'BRIDGE_TRIAL_PASS ' .. kind)
                return done()
            end
            assert(st1.state == 'open', 'cycle 1 did not leave a growing road: ' .. core.serialize(r1))
            assert(st1.bridge and st1.bridge.ran and (st1.bridge.qualified or 0) >= 1, 'bridge discovery found nothing: ' .. core.serialize(r1))
            assert(st1.last_bridge and st1.last_bridge.kind == 'direct', 'latest segment is not a direct bridge: ' .. core.serialize(r1))
            assert(r1.writes > 0)
            local lb = st1.last_bridge
            local deck_y = lb.deck_y
            assert(deck_y == E.y, 'deck_y differs from the seam height: ' .. deck_y .. ' vs ' .. E.y)
            assert(lb.span == SPAN, 'span ' .. tostring(lb.span) .. ' expected ' .. SPAN)
            -- Deck nodes straight from the world.
            core.load_area({x = E.x - 4, y = deck_y - 6, z = -6}, {x = st1.endpoint.x + 8, y = deck_y + 8, z = 6})
            local planks, bad = 0, {}
            for x = gx0, gx1 do for z = -1, 1 do
                local n = core.get_node({x = x, y = deck_y, z = z}).name
                if n == 'mcl_core:wood' then planks = planks + 1 else bad[#bad + 1] = x .. ',' .. z .. '=' .. n end
                for dy = 1, 3 do
                    local up = core.get_node({x = x, y = deck_y + dy, z = z}).name
                    if up ~= 'air' then bad[#bad + 1] = 'headroom ' .. x .. ',' .. (deck_y + dy) .. ',' .. z .. '=' .. up end
                end
            end end
            for x = gx0, gx1 do for _, z in ipairs({-2, 2}) do
                if core.get_node({x = x, y = deck_y, z = z}).name == 'mcl_core:wood' then bad[#bad + 1] = 'stray plank ' .. x .. ',' .. z end
            end end
            assert(planks == SPAN * 3 and #bad == 0, 'deck mismatch: planks=' .. planks .. ' ' .. core.serialize(bad))
            if kind == 'ragged' then
                -- The plank replaced the two-node plant's top half, so no bottom half remains.
                -- The cleared node is air, which adjacent water may then fill; either way no plant remains.
                local left = core.get_node(plant_bottom).name
                assert(left == 'air' or left == 'mcl_core:water_source' or left == 'mcl_core:water_flowing', 'orphan plant half: ' .. left)
                assert(core.get_node(single_plant).name == 'mcl_flowers:dandelion', 'single plant disturbed')
            end
            -- Flush ends: the approach column (row 0, row 1) and the far bank rows are road at deck_y.
            local ends = {}
            for _, x in ipairs({E.x, E.x + 1, gx1 + 1, gx1 + 2}) do
                for z = -1, 1 do
                    local n = core.get_node({x = x, y = deck_y, z = z}).name
                    local above = core.get_node({x = x, y = deck_y + 1, z = z}).name
                    ends[#ends + 1] = x .. ',' .. z .. ':' .. n
                    assert(FULL_ROAD[n] and above == 'air', 'end not flush road at ' .. x .. ',' .. deck_y .. ',' .. z .. ': ' .. n .. ' over ' .. above)
                end
            end
            -- Walk with no jump: reach the new endpoint from the seed road.
            local walked = bridge_walk(E.x - 8, 0, {x1 = E.x - 8, x2 = st1.endpoint.x + 2, z1 = -4, z2 = 4}, 0.5)
            local tip = walked[st1.endpoint.x .. ':' .. st1.endpoint.z]
            assert(tip, 'cannot walk (step<=0.5) from the seed road to the new endpoint ' .. core.serialize(st1.endpoint))
            -- Every plank column must have been reached by that walk.
            for x = gx0, gx1 do assert(walked[x .. ':0'] == deck_y + 0.5, 'deck column not walked at x=' .. x) end
            core.log('action', 'BRIDGE_TRIAL_VERIFY1 ' .. core.serialize({deck_y = deck_y, planks = planks, deck_x = {gx0, gx1},
                far_bank_x = gx1 + 1, flush_columns = ends, walked_columns = (function() local n = 0; for _ in pairs(walked) do n = n + 1 end; return n end)(),
                endpoint = st1.endpoint}))

            cycle(2, function(st2, r2)
                assert(st2.state == 'open', 'cycle 2 not growing: ' .. core.serialize(r2))
                assert(st2.endpoint.x > st1.endpoint.x, 'cycle 2 did not advance past the bridge cycle endpoint')
                assert(st2.endpoint.x > gx1 + 1, 'cycle 2 did not grow from the far bank')
                assert(r2.writes > 0, 'cycle 2 wrote nothing')
                assert(not (st2.bridge and st2.bridge.ran and st2.last_bridge and st2.last_bridge.kind), 'cycle 2 unexpectedly bridged again')
                local walked2 = bridge_walk(E.x - 8, 0, {x1 = E.x - 8, x2 = st2.endpoint.x + 2, z1 = -4, z2 = 4}, 0.5)
                assert(walked2[st2.endpoint.x .. ':' .. st2.endpoint.z], 'cannot walk to the cycle 2 endpoint')
                -- And that the first node of the new road is directly after the bridge's far edge.
                core.log('action', 'BRIDGE_TRIAL_VERIFY2 ' .. core.serialize({endpoint1 = st1.endpoint, endpoint2 = st2.endpoint,
                    far_bank_x = gx1 + 1}))
                core.log('action', 'BRIDGE_TRIAL_PASS ' .. kind)
                done()
            end)
        end)
    end)
end

