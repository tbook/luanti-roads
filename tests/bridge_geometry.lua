-- SPDX-License-Identifier: GPL-3.0-or-later
local geometry = dofile('src/bridge_geometry.lua')
local surface = dofile('src/surface.lua')

local DECK_Y = 6
local MIN_Y, MAX_Y = DECK_Y - 4, DECK_Y + 6
local LANDING = {x=10, y=DECK_Y, z=-7}
local BOUNDS = {min_x=-40, max_x=40, min_z=-40, max_z=40, min_y=MIN_Y, max_y=MAX_Y}
local DIRECTIONS = {{1, 0, 0}, {0, 1, 2}, {-1, 0, 4}, {0, -1, 6}}

local function key(p) return p.x .. ':' .. p.y .. ':' .. p.z end

-- Default world, measured from the landing along the direction. Rows 0 and 1
-- are the near bank. Deck rows are 2..F-1 and row F is the far bank. A river
-- has water one node below the deck over stone. A chasm is air to the floor.
local function default_name(span, gap, row, y)
    local far_row = span + 2
    if row >= 2 and row <= far_row - 1 then
        if y >= DECK_Y then return 'air' end
        if y == DECK_Y - 1 then return gap == 'chasm' and 'air' or 'mcl_core:water_source' end
        return gap == 'chasm' and 'air' or 'mcl_core:stone'
    end
    return y <= DECK_Y and 'mcl_core:stone' or 'air'
end

-- options.overrides maps "row:side:y" (relative to the landing) to a table with
-- name, protected, has_metadata, has_timer, or omit = true.
local function candidate(dir, span, options)
    options = options or {}
    local dx, dz, heading = dir[1], dir[2], dir[3]
    local c = {version=1, kind=options.kind or 'direct', material='mcl_core:wood', width=3,
        deck_y=DECK_Y, deck_start_row=2, length=span, heading=heading,
        landing={x=LANDING.x, y=LANDING.y, z=LANDING.z}, direction={x=dx, z=dz}, observations={}}
    local overrides = options.overrides or {}
    local far_row = span + 2
    for row = 0, far_row + 1 do
        for side = -2, 2 do
            for y = MIN_Y, MAX_Y do
                local ov = overrides[row .. ':' .. side .. ':' .. y] or {}
                if not ov.omit then
                    local x = LANDING.x + dx * row - dz * side
                    local z = LANDING.z + dz * row + dx * side
                    local name = ov.name or default_name(span, options.gap or 'river', row, y)
                    local has_metadata = ov.has_metadata or false
                    local cls = surface.classify({name=name, param2=0}, has_metadata)
                    c.observations[#c.observations + 1] = {x=x, y=y, z=z, name=name, param2=0,
                        has_metadata=has_metadata, has_timer=ov.has_timer or false,
                        protected=ov.protected or false, kind=cls.kind, material=cls.material}
                end
            end
        end
    end
    return c
end

-- Assert acceptance. Returns the evidence for further checks.
local function accepted(c, label, bounds, classify)
    local e, why = geometry.evidence(c, bounds or BOUNDS, classify or surface.classify)
    assert(e, label .. ' was rejected: ' .. tostring(why))
    return e
end

-- Assert rejection with the exact reason, so each case proves its own rule fired.
local function rejected(c, reason, label, bounds, classify)
    local e, why = geometry.evidence(c, bounds or BOUNDS, classify or surface.classify)
    assert(not e and why == reason,
        label .. ': expected rejection "' .. reason .. '", got ' .. tostring(e and 'accepted' or why))
end

local function set_all(overrides, row_from, row_to, side_filter, y, name)
    for row = row_from, row_to do
        for _, side in ipairs(side_filter) do
            overrides[row .. ':' .. side .. ':' .. y] = {name=name}
        end
    end
    return overrides
end

-- Valid spans: river and chasm, every span length and cardinal direction.
for _, dir in ipairs(DIRECTIONS) do
    for span = 1, geometry.MAX_SPAN do
        for _, gap in ipairs({'river', 'chasm'}) do
            local e, why = geometry.evidence(candidate(dir, span, {gap=gap}), BOUNDS, surface.classify)
            assert(e, gap .. ' span ' .. span .. ': ' .. tostring(why))
            assert(#e.deck == 3 * span, 'deck count')
            assert(#e.light_checks == 3 * span, 'light count')
            local f = geometry.footprints(candidate(dir, span))
            local P, P4 = f.far[1], f.far[2]
            assert(P.x == LANDING.x + dir[1] * (span + 3) and P.z == LANDING.z + dir[2] * (span + 3))
            assert(P4.x == LANDING.x + dir[1] * (span + 7) and P4.z == LANDING.z + dir[2] * (span + 7))
            assert(P.y == DECK_Y and P4.y == DECK_Y)
            local seen = {}
            for _, p in ipairs(e.deck) do
                assert(p.y == DECK_Y and not seen[key(p)])
                seen[key(p)] = true
            end
            assert(#e.expectations > 0 and #e.expectations <= 50000)
        end
    end
end

local dir = DIRECTIONS[1]
local span = 4
local far_row = span + 2

-- Ragged banks: natural ground beneath the end rows still crosses.
for _, d in ipairs(DIRECTIONS) do
    local ragged = {}
    set_all(ragged, 2, 2, {-1, 0, 1}, DECK_Y - 1, 'mcl_core:stone')
    set_all(ragged, far_row - 1, far_row - 1, {-1, 0, 1}, DECK_Y - 1, 'mcl_core:stone')
    accepted(candidate(d, 3, {overrides=ragged}), 'ragged end rows')
    -- One open row is enough; the middle row stays water.
    local one_row = {}
    set_all(one_row, 2, 3, {-1, 0, 1}, DECK_Y - 1, 'mcl_core:stone')
    accepted(candidate(d, 3, {overrides=one_row}), 'one open row')
    -- Ground under every deck row is ordinary ground, not a bridge site.
    local all_ground = {}
    set_all(all_ground, 2, far_row - 1, {-1, 0, 1}, DECK_Y - 1, 'mcl_core:stone')
    rejected(candidate(d, 3, {overrides=all_ground}), 'bridge has no gap beneath the deck', 'ground under every row')
    -- A chasm with the same ground is also ordinary ground.
    rejected(candidate(d, 3, {gap='chasm', overrides=all_ground}), 'bridge has no gap beneath the deck',
        'chasm with ground under every row')
end

-- Centre-column rule: a row needs air or water under its centre column only.
do
    local edges_only = {}
    set_all(edges_only, 2, far_row - 1, {-1, 1}, DECK_Y - 1, 'mcl_core:stone')
    -- The centre stays water, so this crosses.
    accepted(candidate(dir, span, {overrides=edges_only}), 'centre column gap')
    local centre_solid = {}
    set_all(centre_solid, 2, far_row - 1, {0}, DECK_Y - 1, 'mcl_core:stone')
    -- Only edge columns are open, so this is ordinary ground.
    rejected(candidate(dir, span, {overrides=centre_solid}), 'bridge has no gap beneath the deck',
        'single edge column gap')
end

-- Each crossing-rule rejection, checked against its own reason.
rejected(candidate(dir, span, {overrides={['2:0:' .. (DECK_Y + 1)]={name='mcl_core:stone'}}}),
    'bridge headroom blocked', 'headroom natural')
rejected(candidate(dir, span, {overrides={['3:1:' .. (DECK_Y + 3)]={name='mcl_chests:chest'}}}),
    'bridge headroom blocked', 'headroom block')
rejected(candidate(dir, span, {overrides={['2:-1:' .. DECK_Y]={protected=true}}}),
    'missing or unsafe bridge observation', 'headroom protected')
rejected(candidate(dir, span, {overrides={['3:0:' .. DECK_Y]={has_metadata=true}}}),
    'missing or unsafe bridge observation', 'headroom metadata')
rejected(candidate(dir, span, {overrides={['4:1:' .. (DECK_Y + 2)]={has_timer=true}}}),
    'missing or unsafe bridge observation', 'headroom timer')
rejected(candidate(dir, span, {overrides={['2:0:' .. DECK_Y]={omit=true}}}),
    'missing or unsafe bridge observation', 'headroom observation missing')
rejected(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y - 1)]={name='mcl_chests:chest'}}}),
    'bridge support invalid', 'support obstacle')
rejected(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y - 2)]={name='mcl_core:lava_source'}}}),
    'bridge lava below deck', 'lava at deck_y-2')
rejected(candidate(dir, span, {overrides={['2:1:' .. (DECK_Y - 4)]={name='mcl_core:lava_flowing'}}}),
    'bridge lava below deck', 'lava at deck_y-4')
rejected(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y - 1)]={name='mcl_core:lava_source'}}}),
    'bridge support invalid', 'lava as support')
rejected(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y - 3)]={omit=true}}}),
    'missing or unsafe bridge observation', 'lava read observation missing')
rejected(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y + 5)]={name='mcl_core:stone'}}}),
    'bridge light column blocked', 'overhang in light window')
rejected(candidate(dir, span, {overrides={['2:1:' .. MAX_Y]={name='mcl_core:leaves'}}}),
    'bridge light column blocked', 'block at window top')
rejected(candidate(dir, span, {overrides={['3:2:' .. DECK_Y]={name='mcl_core:water_source'}}}),
    'bridge liquid beside deck', 'water beside deck at deck_y')
rejected(candidate(dir, span, {overrides={['3:-2:' .. (DECK_Y + 1)]={name='mcl_core:water_flowing'}}}),
    'bridge liquid beside deck', 'flowing water beside deck at deck_y+1')
rejected(candidate(dir, span, {overrides={['2:2:' .. DECK_Y]={name='mcl_core:lava_source'}}}),
    'bridge liquid beside deck', 'lava beside deck')
rejected(candidate(dir, span, {overrides={[far_row .. ':0:' .. (DECK_Y + 1)]={name='mcl_core:stone'}}}),
    'bridge far bank height mismatch', 'far bank one node high')
rejected(candidate(dir, span, {overrides={[far_row .. ':-1:' .. (DECK_Y + 1)]={name='mcl_core:stone'}}}),
    'bridge far bank height mismatch', 'far bank one node high at side')
rejected(candidate(dir, span, {overrides={[far_row .. ':0:' .. (DECK_Y + 1)]={name='mcl_core:water_source'}}}),
    'bridge far bank height mismatch', 'far bank water at deck_y+1')
rejected(candidate(dir, span, {overrides={[far_row .. ':0:' .. DECK_Y]={name='air'}}}),
    'bridge far bank height mismatch', 'far bank one node low')
rejected(candidate(dir, span, {overrides={[far_row .. ':1:' .. DECK_Y]={omit=true}}}),
    'missing or unsafe bridge observation', 'far bank observation missing')

-- Far-bank replaceable plant at deck_y+1 is still clear air to the crossing rule.
accepted(candidate(dir, span, {overrides={[far_row .. ':0:' .. (DECK_Y + 1)]={name='mcl_flowers:tallgrass'}}}),
    'far bank replaceable at deck_y+1')

-- Waterlily is an obstacle, not liquid, so it may sit beside the deck.
accepted(candidate(dir, span, {overrides={['3:2:' .. DECK_Y]={name='mcl_flowers:waterlily'}}}),
    'waterlily beside deck')

-- Protection on read-only support or lava positions does not block the
-- crossing; only writable headroom is checked for it.
accepted(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y - 1)]={protected=true}}}),
    'protected support water')
accepted(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y - 3)]={protected=true}}}),
    'protected lava-read node')
-- Metadata makes surface.classify report an obstacle, so a metadata support
-- node fails the support kind check rather than being waved through.
rejected(candidate(dir, span, {overrides={['3:0:' .. (DECK_Y - 1)]={has_metadata=true}}}),
    'bridge support invalid', 'metadata support node')

-- Light window bounds: max_y must be deck_y+4 at least.
local tight = {min_x=-40, max_x=40, min_z=-40, max_z=40, min_y=MIN_Y, max_y=DECK_Y + 4}
accepted(candidate(dir, span), 'max_y == deck_y+4', tight)
local short_bounds = {min_x=-40, max_x=40, min_z=-40, max_z=40, min_y=MIN_Y, max_y=DECK_Y + 3}
rejected(candidate(dir, span), 'invalid bridge evidence bounds', 'max_y == deck_y+3', short_bounds)
rejected(candidate(dir, span), 'invalid bridge evidence bounds', 'min_y above lava read',
    {min_x=-40, max_x=40, min_z=-40, max_z=40, min_y=DECK_Y - 3, max_y=MAX_Y})

-- Fail-closed classification: a throwing classifier and one that disagrees with
-- the observed kind both reject the read.
rejected(candidate(dir, span), 'missing or unsafe bridge observation', 'classify throws', nil,
    function() error('boom') end)
rejected(candidate(dir, span), 'missing or unsafe bridge observation', 'classify disagrees', nil,
    function(node, metadata)
        if node.name == 'mcl_core:stone' then return {kind='air'} end
        return surface.classify(node, metadata)
    end)

-- Duplicate observations are rejected.
do
    local dup = candidate(dir, span)
    dup.observations[#dup.observations + 1] = dup.observations[1]
    rejected(dup, 'duplicate bridge observation', 'duplicate observation')
end

-- Span bounds.
for _, bad in ipairs({0, -1, geometry.MAX_SPAN + 1, 2.5}) do
    assert(not geometry.footprints(candidate(dir, bad)), 'span ' .. bad .. ' must be rejected')
end
assert(geometry.footprints(candidate(dir, 1)) and geometry.footprints(candidate(dir, geometry.MAX_SPAN)))
accepted(candidate(dir, geometry.MAX_SPAN), 'max span river')

-- Fixed-shape mutations.
local mutations = {
    function(c) c.version = 2 end, function(c) c.material = 'default:wood' end,
    function(c) c.width = 4 end, function(c) c.kind = 'terminal' end,
    function(c) c.deck_y = DECK_Y + 1 end, function(c) c.landing.y = DECK_Y + 1 end,
    function(c) c.deck_start_row = 1 end, function(c) c.direction = {x=1, z=1} end,
    function(c) c.heading = 2 end, function(c) c.heading = nil end,
    function(c) c.landing.x = 31000 end, function(c) c.length = 0 end,
}
for _, mutate in ipairs(mutations) do
    local c = candidate(dir, span); mutate(c)
    assert(not geometry.footprints(c))
    assert(not geometry.evidence(c, BOUNDS, surface.classify))
end
assert(not geometry.footprints(nil))

-- Direct join: the row-1 cap is the seam and the deck must not overlap or touch
-- anything else on the seam.
local function join_patch(c)
    local dx, dz = c.direction.x, c.direction.z
    local patch = {endpoint={x=c.landing.x, y=c.landing.y, z=c.landing.z}, heading=c.heading,
        surfaces={}, preserved={}}
    for side = -1, 1 do
        local x, z = c.landing.x + dx - dz * side, c.landing.z + dz + dx * side
        patch.surfaces[#patch.surfaces + 1] = {x=x, y=DECK_Y, z=z}
        patch.preserved[#patch.preserved + 1] = {x=x, y=DECK_Y, z=z, name='mcl_core:cobble', param2=0}
    end
    return patch
end
for _, d in ipairs(DIRECTIONS) do
    local c = candidate(d, 4)
    accepted(c, 'direct evidence')
    assert(geometry.direct_join(c, join_patch(c)), 'direct join must accept the full cap')
    local brick = join_patch(c)
    for _, q in ipairs(brick.preserved) do q.name = 'mcl_core:stonebrick' end
    assert(geometry.direct_join(c, brick), 'direct join must accept another family full cap')
    local bad = join_patch(c); bad.preserved[1].name = 'mcl_stairs:slab_cobble'
    assert(not geometry.direct_join(c, bad), 'slab cap must be rejected')
    bad = join_patch(c); bad.preserved[2].param2 = 1
    assert(not geometry.direct_join(c, bad), 'rotated cap must be rejected')
    bad = join_patch(c)
    local dx, dz = c.direction.x, c.direction.z
    bad.surfaces[#bad.surfaces + 1] = {x=c.landing.x + 2 * dx, y=DECK_Y, z=c.landing.z + 2 * dz}
    assert(not geometry.direct_join(c, bad), 'deck overlap must be rejected')
    bad = join_patch(c)
    bad.surfaces[#bad.surfaces + 1] = {x=c.landing.x + 2 * dx - dz * 2, y=DECK_Y, z=c.landing.z + 2 * dz + dx * 2}
    assert(not geometry.direct_join(c, bad), 'touch beyond cap must be rejected')
    bad = join_patch(c); bad.heading = (c.heading + 2) % 8
    assert(not geometry.direct_join(c, bad), 'heading mismatch must be rejected')
    bad = join_patch(c); bad.endpoint.x = bad.endpoint.x + 1
    assert(not geometry.direct_join(c, bad), 'endpoint mismatch must be rejected')
    local routed = candidate(d, 4, {kind='routed'})
    assert(not geometry.direct_join(routed, join_patch(routed)), 'routed bridge is not a direct join')
end

-- Ragged banks and plants under the deck (issue #155). Span 6: deck rows 2..7,
-- far row 8. ground() raises (row, side) to natural ground at deck level.
for _, d in ipairs(DIRECTIONS) do
    local STONE = 'mcl_core:stone'
    local function ground_ov(cells, extra)
        local ov = extra or {}
        for _, rc in ipairs(cells) do
            ov[rc[1] .. ':' .. rc[2] .. ':' .. DECK_Y] = {name='mcl_core:dirt_with_grass'}
            ov[rc[1] .. ':' .. rc[2] .. ':' .. (DECK_Y - 1)] = {name='mcl_core:dirt'}
        end
        return ov
    end
    local function run(cells, extra) return candidate(d, 6, {overrides=ground_ov(cells, extra)}) end
    -- Near, far and both banks are accepted, and the deck stays a flat rectangle.
    local e = accepted(run({{2, 1}, {3, 1}, {2, -1}}), 'ragged near bank')
    assert(#e.deck == 18 and #e.clears == 0)
    accepted(run({{7, 0}, {6, 0}, {7, 1}}), 'ragged far bank')
    accepted(run({{2, 1}, {3, 1}, {7, -1}}), 'ragged near and far banks')
    -- A notch narrower than the deck is not a gap: some row needs no ground in any
    -- lane and an open centre column.
    local NOGAP = 'bridge has no gap beneath the deck'
    local lane = {}
    for row = 2, 7 do lane[#lane + 1] = {row, 1} end
    rejected(run(lane), NOGAP, 'two-lane-wide notch (one lane of ground)')
    local trench = {}
    for row = 2, 7 do trench[#trench + 1] = {row, 1}; trench[#trench + 1] = {row, -1} end
    rejected(run(trench), NOGAP, '1-wide trench along the travel direction')
    rejected(candidate(d, 1, {overrides=ground_ov({{2, 1}, {2, -1}})}), NOGAP, '1x1 pit')
    accepted(candidate(d, 1), 'a one-row gap across all three lanes')
    -- One open row suffices even beside ragged rows.
    accepted(run({{2, 1}, {2, -1}, {3, 1}}), 'ragged rows then an open row')
    -- Isolated ground, ground that stops short, and ground that starts late of a bank.
    rejected(run({{4, 1}}), 'bridge deck has isolated ground', 'isolated mid-span ground')
    rejected(run({{2, 1}, {4, 1}}), 'bridge deck has isolated ground', 'near ground then isolated ground')
    rejected(run({{5, 1}, {6, 1}}), 'bridge deck has isolated ground', 'ground that stops short of the far bank')
    -- A row of ground in all three lanes is a deck row only at the start (near bank
    -- running on past the approach cap), at most three rows.
    local function rows(first, last)
        local cells = {}
        for r = first, last do for side = -1, 1 do cells[#cells + 1] = {r, side} end end
        return cells
    end
    accepted(run(rows(2, 2)), 'one leading ground row')
    accepted(run(rows(2, 4)), 'three leading ground rows')
    rejected(candidate(d, 8, {overrides=ground_ov(rows(2, 5))}), 'bridge deck row is all ground', 'four leading ground rows')
    rejected(run({{5, -1}, {5, 0}, {5, 1}}), 'bridge deck row is all ground', 'full ground row mid-span')
    -- Some deck row must still be open beneath its centre column.
    local all = {}
    for row = 2, 7 do all[#all + 1] = {row, 0} end
    rejected(run(all), 'bridge has no gap beneath the deck', 'no open row')
    -- Protection, metadata and timers apply to ragged columns.
    local function at(cell, field)
        local ov = ground_ov({cell})
        ov[cell[1] .. ':' .. cell[2] .. ':' .. DECK_Y][field] = true
        return ov
    end
    for _, field in ipairs({'protected', 'has_metadata', 'has_timer'}) do
        local c = candidate(d, 6, {overrides=at({2, 1}, field)})
        local e2, why = geometry.evidence(c, BOUNDS, surface.classify)
        assert(not e2, 'ragged node with ' .. field .. ' must be rejected')
    end
    -- Headroom above ground still has to be clear.
    rejected(run({{2, 1}}, {['2:1:' .. (DECK_Y + 1)] = {name=STONE}}), 'bridge headroom blocked', 'ground without headroom')
    -- Plants under the deck: single plants stay, trunks and leaves reject.
    local function under(name) return {['4:1:' .. (DECK_Y - 1)] = {name=name}} end
    e = accepted(candidate(d, 6, {overrides=under('mcl_flowers:dandelion')}), 'single plant under the deck')
    assert(#e.clears == 0)
    for _, name in ipairs({'mcl_core:tree', 'mcl_core:leaves', 'mcl_core:acaciatree'}) do
        rejected(candidate(d, 6, {overrides=under(name)}), 'bridge support invalid', name .. ' under the deck')
    end
    -- A two-node plant under the deck: its bottom is cleared with the plank over its top.
    local pair = {['4:1:' .. (DECK_Y - 1)] = {name='mcl_flowers:double_fern'}, ['4:1:' .. DECK_Y] = {name='mcl_flowers:double_fern_top'}}
    e = accepted(candidate(d, 6, {overrides=pair}), 'paired plant under the deck')
    assert(#e.clears == 1 and e.clears[1].y == DECK_Y - 1 and e.clears[1].x == LANDING.x + d[1] * 4 - d[2] * 1
        and e.clears[1].z == LANDING.z + d[2] * 4 + d[1] * 1, 'bottom half position')
    -- Seasons variants of the pair are cleared too.
    local seasons = {['4:1:' .. (DECK_Y - 1)] = {name='seasons:double_grass_spring'}, ['4:1:' .. DECK_Y] = {name='seasons:double_grass_top_spring'}}
    e = accepted(candidate(d, 6, {overrides=seasons}), 'seasons paired plant under the deck')
    assert(#e.clears == 1)
    -- The cleared bottom half is written, so it must be unprotected, with no timer.
    for _, field in ipairs({'protected', 'has_timer', 'has_metadata'}) do
        local ov = {['4:1:' .. (DECK_Y - 1)] = {name='mcl_flowers:double_grass'}, ['4:1:' .. DECK_Y] = {name='mcl_flowers:double_grass_top'}}
        ov['4:1:' .. (DECK_Y - 1)][field] = true
        local e3 = geometry.evidence(candidate(d, 6, {overrides=ov}), BOUNDS, surface.classify)
        assert(not e3, 'paired plant bottom with ' .. field .. ' must be rejected')
    end
    local orphan = {['4:1:' .. (DECK_Y - 1)] = {name='mcl_flowers:double_grass'}}
    rejected(candidate(d, 6, {overrides=orphan}), 'bridge support invalid', 'bottom half without its top')
    local mismatch = {['4:1:' .. (DECK_Y - 1)] = {name='mcl_flowers:double_grass'}, ['4:1:' .. DECK_Y] = {name='mcl_flowers:double_fern_top'}}
    rejected(candidate(d, 6, {overrides=mismatch}), 'bridge support invalid', 'mismatched halves')
end

print('ok - bridge geometry tests')
