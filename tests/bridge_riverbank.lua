-- SPDX-License-Identifier: GPL-3.0-or-later
-- Regression for #155: the real riverbank from a v7 playtest. A road ends at
-- (640,10,5674) heading +x and a river that is not square to the road lies ahead.
-- The nodes below are the actual world nodes for x=631..678, z=5670..5678, y=5..11
-- (air above y=11, stone below y=5), one 7-character string per column, bottom
-- first. Discovery, routing, composition and construction run on them for real.
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local planner = dofile('src/planner.lua')
local plans = dofile('src/plans.lua')
local build = dofile('src/build.lua')
local seam = dofile('src/seam.lua')
local surface = dofile('src/surface.lua')
local geometry = dofile('src/bridge_geometry.lua')
local bridge = dofile('src/bridge_candidates.lua')
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster, edges))
planner.set_seam_dependencies(seam, raster); plans.set_seam_dependency(seam)
build.set_seam_dependencies(seam, raster); build.set_bridge_dependency(geometry)
plans.set_shapes_dependency(dofile('src/road_shapes.lua'))

local LEGEND = {
    a = 'air',
    s = 'mcl_core:stone',
    G = 'mcl_core:dirt_with_grass',
    d = 'mcl_core:dirt',
    n = 'mcl_core:andesite',
    i = 'mcl_core:diorite',
    t = 'mcl_flowers:tallgrass',
    c = 'mcl_core:cobble',
    g = 'mcl_core:granite',
    k = 'mcl_core:stone_with_coal',
    l = 'mcl_flowers:clover',
    D = 'mcl_flowers:double_grass',
    T = 'mcl_flowers:double_grass_top',
    m = 'mcl_core:mossycobble',
    A = 'mcl_core:andesite_smooth'
}
local ROWS = {
    'iiiiiGD iiiiiGt iiiiiGa iiiiiGa siiiiGl sssssGa iiisnGa iiiidGa iiiidGt iiiidGt iiisdGt ssssdGa ssssdGa ssssdGa ssssdGl ssssdGa ssssdGa ssssdGa ssssdGt ssssdGa ssssdGa ssssdGa ssssdGt ksssdGt ssssdGa ssskdGa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa snndGaa snnnndG snnnndG snnnndG snnnndG snnnndG snnnndG ssssssd ssssssd',  -- z=5670
    'iiiiiGa iiiiiGa iiiiiGa iiiiiGa siiiiGt ssssnGa sssnnGa ssssdGa ssssdGt ssssdGa ssssdGa ssssdGa ssssdGa ssssdGa ssssdGa ssssdGt ssssdGl ssskdGt ssssdGa ssssdGa ssssdGa ksssdGa ssssdGa ssssdGa ssssdGt aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa ssdGaaa snnnndG snnnndG snnnndG snnnndG snnnndG snnnndG snnnndG sssssdG ssssssd',  -- z=5671
    'iiiiiGa iiiiiGa iiiiiGa iiiiiGa siiiiGa sssnnGt sssnnGa sssnnGa ssssdGa ssssdGa ssssdGt ssssdGa ssssdGa ssssdGa ssssdGa ssskdGa ssssdGa ssskdGa ssssdGa ssssdGt ssssdGa ssssdGa ssssdGa ssssdGa skkdGaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa dGaaaaa sssssdG snnnndG snnnndG snnnndG snnnndG snnnndG snnnndG snnnndG sssssdG sssssdG',  -- z=5672
    'issnnca isssnca issssma issssca sssssca ssssnca sssnnAa ssssnca sssssca ssssdca ssssdca ssssdGa ssssdGa ssskdGa ssskdGa ssssdGa ssssdGa ssssdGa nnssdGD nnssdGa nnssdGa ssssdGa ssssdGa sksdGaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa ssssdGa ssssdGa snnndGa snnnndG snnnndG snnnndG snnnndG snnnndG snnnndG sssssdG sssssdG',  -- z=5673
    'isssnca issssma issssca issssca sssssca sssssca ssssnca sssssca sssssca sssssma ssssdca ssssdGa ssssdGt ssskdGa ssssdGa ssssdGa ssssdGa nnssdGa nnnsdGa nnnsdGa nnnsdGa nnssdGa ssssdGa sdGtaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa ssdGDTa ssssdGa ssssdGt ssssdGa ssssdGa sssssdG sssssdG sssssdG gssssdG gssssdG gssssdG sssssdG',  -- z=5674
    'issssca issssca issssca issssca sssssca sssssca sssssca sssssca sssssAa sssssca sssssca ssssdGt ssssdGa gsssdGa gsssdGl ssssdGa ssssdGa nnssdGt nnnsdGa nnnsdGa nnnsdGt nnssdGa ssdGtaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa dGaaaaa ssssdGa ssssdGa ssssdGa ssssdGa ssssdGa ssssdGa sssssdG gssssdG gssssdG gssssdG gssssdG gssssdG',  -- z=5675
    'issssGa issssGa issssGa issssGt sssssGa sssssGa sssssGa sssssGa sssssGa ssssGaa ssssGta sssdGaa gssdGaa ggsdGaa ggsdGaa ggsdGaa gssdGaa nnsdGla nnndGaa nnndGaa nnndGta nnsdGaa dGaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa sssdGaa ssssdGa ssssdGt ssssdGl ssssdGt ssssdGa gsssdGa gsssdGa gsssdGa gssssdG gssssdG gssssdG gssssdG',  -- z=5676
    'sssssGa sssssGt sssssGa ssssGaa ssssGla ssssGaa ssssGaa ssssGaa ssssGaa ssssGaa ssssGaa gsssGaa ggsdGaa nnsdGaa nngdGaa nnsdGaa nnsdGaa nnsdGaa nnsdGaa nnsdGaa nnsdGaa gsdGaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa sdGaaaa ssssdGa ssssdGa ssssdGa ssssdGa ssssdGt gsssdGa gsssdGa gsssdGa gsssdGa gsssdGa gssssdG gssssdG gssssdG',  -- z=5677
    'ssssGaa ssssGta ssssGaa ssssGaa ssssGaa ssssGla ssssGaa ssssGaa ssssGaa ssssGaa ssssGaa gsssGaa ggssGaa nngdGaa nngdGaa nnsdGaa nnsdGta nnsdGaa nnsdGaa nnsdGaa sssdGaa dGaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa aaaaaaa sssdGaa ssssdGD ssssdGa ssssdGa ssssdGa gsssdGa gsssdGa gsssdGa gsssdGa gsssdGl gsssdGa gsssdGa gssssdG sssssdG',  -- z=5678
}
local X0, Z0, Y0 = 631, 5670, 5
local BOUNDS = {min_x = 631, max_x = 678, min_z = 5670, max_z = 5678, min_y = 0, max_y = 20}
local world = {}
for i, row in ipairs(ROWS) do
    local x = X0
    for col in row:gmatch('%S+') do
        if #col == 7 then
            for j = 1, 7 do
                world[x .. ':' .. (Y0 + j - 1) .. ':' .. (Z0 + i - 1)] = LEGEND[col:sub(j, j)]
            end
            x = x + 1
        end
    end
end
-- The landing's side lane really is two nodes below deck level, under tallgrass.
assert(world['653:10:5675'] == 'air' and world['653:9:5675'] == 'mcl_flowers:tallgrass' and world['653:8:5675'] == 'mcl_core:dirt_with_grass')
local function key(p) return p.x .. ':' .. p.y .. ':' .. p.z end
local overlay = {}
local function name_at(p)
    local o = overlay[key(p)]
    if o then return o end
    if p.x < BOUNDS.min_x or p.x > BOUNDS.max_x or p.z < BOUNDS.min_z or p.z > BOUNDS.max_z then return nil end
    if p.y < Y0 then return 'mcl_core:stone' end
    if p.y > 11 then return 'air' end
    return world[key(p)]
end
local access = {
    get_node = function(p) local n = name_at(p); return n and {name = n, param2 = (n:find('grass') or n:find('clover')) and 1 or 0} end,
    has_metadata = function() return false end,
    is_protected = function() return false end,
    get_natural_light = function(p) return name_at(p) == 'air' and 15 or 0 end,
}
local function no_timer() return false end

-- The seed road: straight, heading +x, ending at E. Its preserved nodes are the real ones.
local E = {x = 640, y = 10, z = 5674}
local a, b = {x = 632, y = 10, z = 5674}, {x = 636, y = 10, z = 5674}
local surfaces = assert(raster.join(assert(raster.segment(a, b)), assert(raster.segment(b, E)))).columns
local source = {centerline = {a, b, E}, headings = {0, 0}, expectations = {}, writes = {}}
local snapshot = {}
for _, p in ipairs(surfaces) do for y = 9, 13 do
    local n = name_at({x = p.x, y = y, z = p.z})
    local c = surface.classify({name = n, param2 = 0}, false)
    source.expectations[#source.expectations + 1] = {x = p.x, y = y, z = p.z, kind = c.kind, material = c.material, protected = false}
    snapshot[#snapshot + 1] = {x = p.x, y = y, z = p.z, name = n, param2 = 0, has_metadata = false, protected = false, has_timer = false}
    if y == 10 then source.writes[#source.writes + 1] = {x = p.x, y = y, z = p.z, kind = 'road'} end
end end
local patch = assert(seam.derive(raster, source, surfaces, snapshot, surface.classify))
for _, p in ipairs(patch.preserved) do p.name = name_at(p); p.param2 = 0 end

-- Discovery on the real nodes.
local terrain = assert(surface.inspect(BOUNDS, 'roads', access, surface.classify))
local job = assert(bridge.new({owner = 'roads', bounds = BOUNDS}, E, {x = 1, z = 0}, access, surface.classify, no_timer, {}, patch, geometry))
while job.status == 'running' do job:step(1000) end
assert(job.status == 'succeeded', tostring(job.error and job.error.reason))
local candidate
for _, c in ipairs(job.candidates) do
    if c.landing.x == 652 and c.landing.y == 10 and c.landing.z == 5674 then candidate = c end
end
assert(candidate and candidate.kind == 'routed' and candidate.span == 14 and candidate.deck_y == 10,
    'the riverbank qualifies as a routed span-14 bridge')
assert(geometry.evidence(candidate, BOUNDS, surface.classify))

-- The route to the landing, then composition.
local request = {start = E, goal = candidate.landing, start_heading = 0, start_seam = patch, bridge = candidate,
    goal_attachment = {version = 1, kind = 'bridge', headings = {0}},
    provenance = {start = {origin = 'growth_seam', requested = {x = 640, y = 10.5, z = 5674}, ground = E, resolved = E},
        goal = {requested = {x = 652, y = 10.5, z = 5674}, ground = candidate.landing, resolved = candidate.landing}}}
local config = {road_material = 'mcl_core:cobble', max_expansions = 4000, seam_access = access, seam_has_timer = no_timer}
local search = assert(planner.new(terrain, request, config))
local result = search:step({max_expansions = 4000})
while result.status == 'running' do result = search:step({max_expansions = 4000}) end
assert(result.status == 'succeeded', tostring(result.error and result.error.reason))
local plan, why = plans.compose(terrain, result.route, {road_material = 'mcl_core:cobble', seam_access = access,
    seam_has_timer = no_timer, bridge_geometry = geometry, bridge_classify = surface.classify})
assert(plan, why and why.reason)
assert(plan.version == 5 and plan.bridge.geometry.length == 14)
local cleared = {}
for _, w in ipairs(plan.writes) do if w.kind == 'air' and w.y == 9 then cleared[#cleared + 1] = key(w) end end
assert(#cleared == 1 and cleared[1] == '667:9:5674', 'the double grass bottom under the deck is cleared')

-- Construction with the real builder over the same nodes.
local queue, outcome = {}, nil
local job2, err = build.new(plan, {after = function(_, f) queue[#queue + 1] = f end, load = function() end,
    now = function() return 0 end, access = access, has_timer = no_timer, classify = surface.classify,
    write = function(p, n) overlay[key(p)] = n.name end}, function(e) outcome = e or 'ok' end)
assert(job2, err and err.reason)
while #queue > 0 do table.remove(queue, 1)() end
assert(outcome == 'ok', type(outcome) == 'table' and outcome.reason or tostring(outcome))
for x = 654, 667 do for z = 5673, 5675 do
    assert(overlay[x .. ':10:' .. z] == 'mcl_core:wood', 'plank at ' .. x .. ',' .. z)
    for y = 11, 13 do assert(name_at({x = x, y = y, z = z}) == 'air', 'headroom at ' .. x .. ',' .. y .. ',' .. z) end
end end
assert(name_at({x = 667, y = 9, z = 5674}) == 'air', 'no orphan double grass half')
assert(name_at({x = 668, y = 10, z = 5674}) ~= 'mcl_core:wood', 'the far bank is not planked')
print('ok - real riverbank (#155): discovery, route, compose and build')
