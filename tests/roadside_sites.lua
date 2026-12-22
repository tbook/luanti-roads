-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside siting (#196): spacing gate, candidates (rotation, entrance, setback),
-- rejects, protected runs, the terrain check, and growth:road_columns.
local sites = dofile('src/roadside_sites.lua')
local place = dofile('src/roadside_place.lua')
local count = 0
local function test(name, f)
    local ok, err = pcall(f)
    if not ok then error('roadside sites ' .. name .. ': ' .. tostring(err)) end
    count = count + 1
end
local C = sites.CONSTANTS

-- Schematic in the catalog shape: 9 wide, 9 high, 8 deep, door on the -Z side.
local HUT = {
    size = {x = 9, y = 9, z = 8}, entrance_kind = 'door', entrance = {x = 4, y = 2, z = 2},
}
local OBJECT = {size = {x = 5, y = 4, z = 7}, entrance_kind = 'object'}

local function leg_x() return {{x = 0, y = 0, z = 0}, {x = 100, y = 0, z = 0}} end
local function leg_z() return {{x = 0, y = 0, z = 0}, {x = 0, y = 0, z = 100}} end
local function leg_diag() return {{x = 0, y = 0, z = 0}, {x = 100, y = 0, z = 100}} end
local function leg_anti() return {{x = 0, y = 0, z = 0}, {x = -100, y = 0, z = 100}} end

-- The road lies on the side of the footprint that the rotation faces.
local function faces_road(c)
    local r, p = c.rect, c.road
    if c.rotation == 0 then return p.z < r.z1 end
    if c.rotation == 180 then return p.z > r.z2 end
    if c.rotation == 90 then return p.x < r.x1 end
    return p.x > r.x2
end

test('hash is stable and spreads different segment ids', function()
    assert(sites.hash('auto:3:-2') == sites.hash('auto:3:-2'))
    assert(sites.hash('auto:3:-2') ~= sites.hash('auto:3:-1'))
end)

test('leg candidates: six per leg, rotation 0 and 180 on an x leg, first side from hash', function()
    local list = sites.candidates(leg_x(), HUT, 0)
    assert(#list == 6, 'got ' .. #list)
    -- hash 0: first side +Z (road at -Z, rotation 0), setback 5, gap 7 from the centerline.
    local a = list[1]
    assert(a.rotation == 0 and a.road.x == 25 and a.road.z == 0)
    assert(a.rect.z1 == 7 and a.rect.z2 == 14, 'footprint rows ' .. a.rect.z1 .. '..' .. a.rect.z2)
    assert(a.rect.x1 == 21 and a.rect.x2 == 29, 'footprint columns')
    assert(a.pos.x == 21 and a.pos.z == 7 and a.pos.y == 0 and a.road_y == 0)
    local b = list[2]
    assert(b.rotation == 180 and b.rect.z1 == -14 and b.rect.z2 == -7, 'the other side, rotation 180')
    assert(b.rect.x1 == 21, 'entrance at the leg point x')
    local hash_side = sites.candidates(leg_x(), HUT, 1)
    assert(hash_side[1].rotation == 180, 'an odd hash starts on the other side')
end)

test('leg candidates: rotations 90 and 270 on a z leg, footprint swapped', function()
    local list = sites.candidates(leg_z(), HUT, 0)
    local a = list[1]
    -- Road at +X of the footprint: rotation 270, footprint 8 wide in x and 9 deep in z.
    assert(a.rotation == 270, 'rotation ' .. a.rotation)
    assert(a.rect.x2 - a.rect.x1 == 7 and a.rect.z2 - a.rect.z1 == 8)
    assert(a.rect.x2 == -7, 'setback 5 gives the footprint edge 7 nodes off the leg')
    local b = list[2]
    assert(b.rotation == 90 and b.rect.x1 == 7, 'the other side is rotation 90')
    -- Entrance (rotated offset 5, 2, 4) lines up with the leg point on z.
    local eo = place.rotate_offset(HUT.size, HUT.entrance, 270)
    assert(a.pos.z + eo.z == a.road.z, 'entrance z lines up with the leg point')
end)

test('every candidate faces the road, sits at the setback and lines up its entrance', function()
    local legs = {leg_x(), leg_z(), leg_diag(), leg_anti()}
    for _, leg in ipairs(legs) do
        for hash = 0, 7 do
            local setback = C.SETBACK_MIN + math.floor(hash / 4) % (C.SETBACK_MAX - C.SETBACK_MIN + 1)
            for _, c in ipairs(sites.candidates(leg, HUT, hash)) do
                assert(faces_road(c), 'rotation ' .. c.rotation .. ' does not face the road')
                local r, p = c.rect, c.road
                local gap
                if c.rotation == 0 then gap = r.z1 - p.z
                elseif c.rotation == 180 then gap = p.z - r.z2
                elseif c.rotation == 90 then gap = r.x1 - p.x
                else gap = p.x - r.x2 end
                assert(gap == setback + C.ROAD_HALF_WIDTH + 1, 'gap ' .. gap .. ' for hash ' .. hash)
                local eo = place.rotate_offset(HUT.size, HUT.entrance, c.rotation)
                if c.rotation == 0 or c.rotation == 180 then
                    assert(c.pos.x + eo.x == p.x, 'entrance x does not line up')
                else
                    assert(c.pos.z + eo.z == p.z, 'entrance z does not line up')
                end
            end
        end
    end
end)

test('diagonal legs snap to a cardinal, the hash picks the axis on an exact diagonal', function()
    for _, leg in ipairs({leg_diag(), leg_anti()}) do
        local seen = {}
        for hash = 0, 3 do
            local list = sites.candidates(leg, HUT, hash)
            assert(#list == 6)
            for _, c in ipairs(list) do
                assert(c.rotation == 0 or c.rotation == 90 or c.rotation == 180 or c.rotation == 270)
                assert(faces_road(c))
                seen[c.rotation] = true
            end
        end
        -- Both axes get used across the hashes.
        assert(seen[0] or seen[180], 'no z-facing candidate')
        assert(seen[90] or seen[270], 'no x-facing candidate')
    end
    -- hash 0 (no z pick) takes the x axis, hash 2 (z pick) takes the z axis, on the same leg.
    assert(sites.candidates(leg_diag(), HUT, 0)[1].rotation == 270)
    assert(sites.candidates(leg_diag(), HUT, 2)[1].rotation == 0)
end)

test('an object entry is centred on the leg point', function()
    local c = sites.candidates(leg_x(), OBJECT, 0)[1]
    -- rotation 0: width 5 (x), depth 7 (z); centred on x = 25.
    assert(c.rotation == 0 and c.rect.x1 == 25 - 2 and c.rect.x2 == 25 + 2, 'x centre')
end)

test('degenerate legs give no candidates', function()
    assert(#sites.candidates({{x = 0, y = 0, z = 0}}, HUT, 0) == 0)
    assert(#sites.candidates({{x = 4, y = 0, z = 4}, {x = 4, y = 0, z = 4}}, HUT, 0) == 0)
end)

test('gate: a recorded site within D skips the leg, and so does an unreadable store', function()
    local ok, why = sites.gate('seg-a', {x = 0, y = 0, z = 0},
        function() return {id = 'x'}, 10 end, function() return false end)
    assert(not ok and why == 'site')
    ok, why = sites.gate('seg-a', {x = 0, y = 0, z = 0}, function() return nil, {code = 'unreadable'} end,
        function() return false end)
    assert(not ok and why == 'store_unreadable')
end)

test('gate: a town or village within D skips the leg, an unreadable provider too', function()
    local ok, why = sites.gate('seg-a', {x = 0, y = 0, z = 0}, function() return nil end,
        function() return true end)
    assert(not ok and why == 'settlement')
    ok, why = sites.gate('seg-a', {x = 0, y = 0, z = 0}, function() return nil end,
        function() return nil, 'unreadable' end)
    assert(not ok and why == 'settlements_unreadable')
end)

test('gate: the distance is randomised per segment in 200..320 and passes when clear', function()
    local seen_d = {}
    for i = 1, 40 do
        local seg = 'auto:' .. i .. ':0'
        local ok, d = sites.gate(seg, {x = 0, y = 0, z = 0}, function() return nil end, function() return false end)
        assert(ok and d >= C.SPACING_MIN and d <= C.SPACING_MAX, 'D ' .. tostring(d))
        seen_d[d] = true
    end
    local distinct = 0
    for _ in pairs(seen_d) do distinct = distinct + 1 end
    assert(distinct > 5, 'D is not spread over the range')
    -- The radius passed to both queries is that D.
    local radii = {}
    local ok, d = sites.gate('seg-q', {x = 1, y = 0, z = 1}, function(p, r)
        radii[#radii + 1] = r; return nil end,
        function(p, r) radii[#radii + 1] = r; return false end)
    assert(ok and radii[1] == d and radii[2] == d, 'both queries use D')
end)

-- Road columns fixture: plain road, bridge, dock, track as {x,y,z,kind}.
local function road_fn(columns)
    return function(rect, limit)
        local out = {}
        for _, c in ipairs(columns) do
            if c.x >= rect.x1 and c.x <= rect.x2 and c.z >= rect.z1 and c.z <= rect.z2 then out[#out + 1] = c end
        end
        if #out > limit then return nil, 'budget' end
        return out
    end
end
local function cand(x1, z1, x2, z2)
    return {rect = {x1 = x1, z1 = z1, x2 = x2, z2 = z2}, pos = {x = x1, y = 0, z = z1}, rotation = 0}
end

test('reject: a road column inside the yard, but not outside it', function()
    -- Yard is the footprint grown by 2: x 19..31, z 5..16 for the footprint 21..29, 7..14.
    local c = cand(21, 7, 29, 14)
    assert(sites.reject_reason(c, road_fn({{x = 25, y = 0, z = 5, kind = 'road'}}), {}) == 'road_overlap')
    assert(sites.reject_reason(c, road_fn({{x = 25, y = 0, z = 4, kind = 'road'}}), {}) == nil)
end)

test('reject: budget and unreadable road columns skip the building', function()
    local c = cand(21, 7, 29, 14)
    assert(sites.reject_reason(c, function() return nil, 'budget' end, {}) == 'road_budget')
    assert(sites.reject_reason(c, function() return nil, {code = 'x'} end, {}) == 'road_unreadable')
end)

test('reject: the road query covers the LV volume and uses the column limit', function()
    local c = cand(21, 7, 29, 14)
    local seen
    sites.reject_reason(c, function(rect, limit) seen = {rect = rect, limit = limit}; return {} end, {})
    assert(seen.limit == C.ROAD_COLUMN_LIMIT)
    assert(seen.rect.x1 == 21 - C.VOLUME_MARGIN and seen.rect.z2 == 14 + C.VOLUME_MARGIN)
end)

test('reject: a bridge, dock or track in the LV volume', function()
    -- Outside the yard but inside the volume.
    local c = cand(21, 7, 29, 14)
    assert(sites.reject_reason(c, road_fn({{x = 25, y = 0, z = 14 + C.VOLUME_MARGIN - 1, kind = 'bridge'}}), {}) == 'non_plain_road')
    assert(sites.reject_reason(c, road_fn({{x = 25, y = 0, z = 60, kind = 'dock'}}), {}) == nil)
end)

test('reject: a player within 24 nodes of the footprint', function()
    local c = cand(21, 7, 29, 14)
    assert(sites.reject_reason(c, road_fn({}), {{x = 50, y = 0, z = 10}}) == 'player')
    assert(sites.reject_reason(c, road_fn({}), {{x = 60, y = 0, z = 10}}) == nil)
end)

test('reject: a site beyond +-31000', function()
    assert(sites.reject_reason(cand(30995, 0, 31005, 5), road_fn({}), {}) == 'beyond_world')
    assert(sites.reject_reason(cand(-31005, 0, -30995, 5), road_fn({}), {}) == 'beyond_world')
    assert(sites.reject_reason(cand(0, 0, 5, 5), road_fn({}), {}) == nil)
end)

test('protected runs merge x-runs per z with margin 1 and ignore columns outside the rect', function()
    local cols = {
        {x = 1, y = 0, z = 5}, {x = 2, y = 0, z = 5}, {x = 3, y = 0, z = 5}, {x = 5, y = 0, z = 5},
        {x = 2, y = 0, z = 7}, {x = 2, y = 3, z = 7}, {x = 20, y = 0, z = 5},
    }
    local runs = sites.protected_runs(cols, {x1 = 0, z1 = 0, x2 = 10, z2 = 10})
    assert(#runs == 3, 'runs ' .. #runs)
    assert(runs[1].x0 == 1 and runs[1].x1 == 3 and runs[1].z0 == 5 and runs[1].z1 == 5 and runs[1].margin == 1)
    assert(runs[2].x0 == 5 and runs[2].x1 == 5 and runs[2].z0 == 5)
    assert(runs[3].x0 == 2 and runs[3].x1 == 2 and runs[3].z0 == 7 and runs[3].z1 == 7)
    assert(#sites.protected_runs({}, {x1 = 0, z1 = 0, x2 = 1, z2 = 1}) == 0)
end)

-- Terrain: a small footprint of natural ground, with per-column overrides.
local SMALL = cand(0, 0, 1, 1)
local function terrain(overrides)
    return function(x, z)
        local o = overrides and overrides[x .. ':' .. z]
        if o then return o.y, o.class or {kind = 'natural'} end
        return 10, {kind = 'natural'}
    end
end

test('terrain: natural ground passes with the lower median as ground', function()
    local ground = sites.check_site(SMALL, 10, terrain(nil))
    assert(ground == 10)
    -- Footprint heights 9, 9, 10, 12: the lower median is 9 (the upper one would be 10).
    local g = sites.check_site(SMALL, 10, terrain({['0:0'] = {y = 9}, ['1:0'] = {y = 9}, ['1:1'] = {y = 12}}))
    assert(g == 9, 'lower median of 9,9,10,12 is 9, got ' .. tostring(g))
end)

test('terrain: unknown, obstacle and water columns reject, replaceable does not', function()
    local _, why = sites.check_site(SMALL, 10, terrain({['1:0'] = {y = 10, class = {kind = 'unknown'}}}))
    assert(why == 'unknown')
    _, why = sites.check_site(SMALL, 10, terrain({['1:0'] = {y = 10, class = {kind = 'obstacle'}}}))
    assert(why == 'obstacle')
    _, why = sites.check_site(SMALL, 10, terrain({['1:0'] = {y = 10, class = {kind = 'water'}}}))
    assert(why == 'water')
    _, why = sites.check_site(SMALL, 10, function() return nil end)
    assert(why == 'unknown', 'no surface reads as unknown')
    assert(sites.check_site(SMALL, 10, terrain({['1:0'] = {y = 10, class = {kind = 'replaceable'}}})) == 10)
end)

test('terrain: spread over 4 rejects, 4 passes', function()
    local _, why = sites.check_site(SMALL, 5, terrain({['0:0'] = {y = 5, class = {kind = 'natural'}}, ['1:1'] = {y = 10}}))
    assert(why == 'spread', 'got ' .. tostring(why))
    assert(sites.check_site(SMALL, 10, terrain({['0:0'] = {y = 6}})) == 10, 'spread of exactly 4 passes')
    assert(sites.check_site(SMALL, 7, terrain({['1:1'] = {y = 11}})) == 10)
end)

test('terrain: ground more than 3 from the road rejects, 3 passes', function()
    local _, why = sites.check_site(SMALL, 14, terrain(nil))
    assert(why == 'grade')
    assert(sites.check_site(SMALL, 13, terrain(nil)) == 10)
end)

test('terrain: a protected column rejects, is_protected false passes', function()
    local _, why = sites.check_site(SMALL, 10, terrain(nil), function() return true end)
    assert(why == 'protected')
    assert(sites.check_site(SMALL, 10, terrain(nil), function() return false end) == 10)
end)

-- growth:road_columns over a real growth store (tests/growth_fixture.lua).
local fixture = dofile('tests/growth_fixture.lua')
local raster = dofile('src/raster.lua')
local growth_store = dofile('src/growth_store.lua')
local function seed_segment(h, id, centerline, bridge)
    local list = {}
    for i = 1, #centerline - 1 do
        for _, p in ipairs(raster.segment(centerline[i], centerline[i + 1]).columns) do list[#list + 1] = p end
    end
    local seen, cells, bounds = {}, {}, nil
    for _, p in ipairs(list) do
        local c = growth_store.cell(p.x, p.z)
        if not seen[c] then seen[c] = true; cells[#cells + 1] = c end
        bounds = bounds or {x1 = p.x, z1 = p.z, x2 = p.x, z2 = p.z}
        bounds.x1 = math.min(bounds.x1, p.x); bounds.x2 = math.max(bounds.x2, p.x)
        bounds.z1 = math.min(bounds.z1, p.z); bounds.z2 = math.max(bounds.z2, p.z)
    end
    table.sort(cells)
    local record = {schema = 1, kind = 'segment', id = id, centerline = centerline, bridge = bridge}
    assert(h.growth_store:save_record(record))
    assert(h.growth_store:update(function(d)
        d.segs[id] = {kind = 'segment', state = 'built', writes = 'all', cells = cells, bounds = bounds, bytes = 100}
        return true
    end))
end

test('growth:road_columns returns plain and bridge columns inside the rect, with budget', function()
    local h = fixture.harness()
    local plain = {{x = 0, y = 0, z = 0}, {x = 4, y = 0, z = 0}, {x = 8, y = 0, z = 0}, {x = 12, y = 0, z = 0}}
    local bridge = {{x = 0, y = 3, z = 40}, {x = 4, y = 3, z = 40}, {x = 8, y = 3, z = 40}, {x = 12, y = 3, z = 40}}
    seed_segment(h, 'road-plain:s1', plain)
    seed_segment(h, 'road-bridge:s1', bridge, {kind = 'span'})
    -- Expected columns come from the raster, filtered to each query rect.
    local function expected(centerline, rect)
        local seen, n = {}, 0
        for i = 1, #centerline - 1 do
            for _, p in ipairs(raster.segment(centerline[i], centerline[i + 1]).columns) do
                local k = p.x .. ':' .. p.z
                if not seen[k] and p.x >= rect.x1 and p.x <= rect.x2 and p.z >= rect.z1 and p.z <= rect.z2 then
                    seen[k] = true; n = n + 1
                end
            end
        end
        return n
    end
    local near = {x1 = -5, z1 = -5, x2 = 15, z2 = 5}
    local cols, err = h.growth:road_columns(near, 1000)
    assert(cols, err and err.reason or err)
    local want = expected(plain, near)
    assert(want > 0 and #cols == want, 'plain columns: got ' .. #cols .. ' want ' .. want)
    for _, c in ipairs(cols) do assert(c.kind == 'road' and c.y == 0 and c.z >= -5 and c.z <= 5) end
    local far = {x1 = -5, z1 = 35, x2 = 15, z2 = 45}
    local bridged = assert(h.growth:road_columns(far, 1000))
    assert(#bridged == expected(bridge, far) and #bridged > 0)
    assert(bridged[1].kind == 'bridge' and bridged[1].y == 3)
    assert(#assert(h.growth:road_columns({x1 = 100, z1 = 100, x2 = 110, z2 = 110}, 10)) == 0)
    -- Both segments together exceed the limit, so the query reports the budget.
    local all = {x1 = -5, z1 = -5, x2 = 15, z2 = 45}
    local total = expected(plain, all) + expected(bridge, all)
    assert(total > 10, 'the budget case needs more than 10 columns')
    local over, why = h.growth:road_columns(all, 10)
    assert(over == nil and why == 'budget', 'budget limit')
    assert(#assert(h.growth:road_columns(all, total)) == total, 'a limit equal to the count is allowed')
    local bad, berr = h.growth:road_columns(near)
    assert(bad == nil and type(berr) == 'table', 'a limit is required')
end)

print('roadside sites: ' .. count .. ' tests passed')
