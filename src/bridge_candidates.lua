-- SPDX-License-Identifier: GPL-3.0-or-later
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
-- Read-only resumable bridge discovery, the bridge counterpart of
-- dock_candidates.lua. Each site reads only the nodes the crossing rule names
-- (docs/bridges.md, Crossing rule and Discovery). Call step from the caller's
-- scheduled work loop; no mapblocks are loaded or emerged here.
--
-- Cycle token: the token from dock_candidates.new_cycle() is used only as an
-- identity. This module keeps its own per-cycle state (node memo, bridge
-- observation counter, active flag), so bridge reads never spend the dock
-- job's counter and a dock job never blocks a bridge job.
--
-- The geometry module is passed in as the last argument, because src modules
-- receive their dependencies rather than loading each other.
local bridge = {}
local MAX_RESULTS = 3
local BRIDGE_MAX_OBSERVATIONS = 40000
-- Routed landings sit on the seam lattice (E + 4k) ahead of the endpoint.
local FORWARD_MIN, FORWARD_MAX, FORWARD_STEP = 4, 32, 4
local LATERAL_MAX, LATERAL_STEP = 12, 4
-- Routed deck height is the natural surface at L, searched this far above and
-- below the endpoint height. A larger height change is not a bridge site.
local ROUTED_HEIGHT_RANGE = 4
bridge.BRIDGE_MAX_OBSERVATIONS = BRIDGE_MAX_OBSERVATIONS
bridge.MAX_RESULTS = MAX_RESULTS

local cycles = setmetatable({}, {__mode = 'k'})
local BOUNDS = {'min_x', 'max_x', 'min_y', 'max_y', 'min_z', 'max_z'}
local DIRECT = {[0] = {1, 0}, [2] = {0, 1}, [4] = {-1, 0}, [6] = {0, -1}}
local WATER = {['mcl_core:water_source'] = true, ['mcl_core:water_flowing'] = true}

local function integer(n) return type(n) == 'number' and n == math.floor(n) and math.abs(n) <= 31000 end
local function copy(t) if type(t) ~= 'table' then return t end local r = {} for k, v in pairs(t) do r[k] = copy(v) end return r end
local function fail(reason) return nil, {code = 'invalid_config', reason = reason} end
local function is_lava(name) return name:find('lava', 1, true) ~= nil end
local function is_liquid(n) return n.kind == 'water' or WATER[n.name] == true or is_lava(n.name) end
local function observation(n)
    return {x = n.x, y = n.y, z = n.z, name = n.name, param2 = n.param2, has_metadata = n.has_metadata,
        has_timer = n.has_timer, protected = n.protected, kind = n.kind, material = n.material}
end
local function distance2(c) return c.forward * c.forward + c.lateral * c.lateral end

-- Forward-reachable landings (docs/bridges.md, Discovery). Route steps are 4
-- nodes in a relative heading r (0 = deck direction, 2 = lateral positive).
-- Diagonals add 4 to both forward and lateral. Each step changes heading by at
-- most 1 and stays within 90 degrees of the deck. The first step is measured
-- from the seam heading, and the last step must be in the deck direction.
-- Returns a function(forward, lateral) -> boolean, or nil when the seam heading
-- is not a valid 0..7 heading (every landing is then treated as reachable).
local STEP = {[-2] = {0, -1}, [-1] = {1, -1}, [0] = {1, 0}, [1] = {1, 1}, [2] = {0, 1}}
local LATERAL_BOUND = FORWARD_MAX / FORWARD_STEP
local function reachable_set(seam, deck)
    if not integer(seam) or seam < 0 or seam > 7 then return nil end
    local start = (seam - deck) % 8
    if start >= 5 then start = start - 8 end
    local queue, seen, reached = {{0, 0, start}}, {[0 .. ':0:' .. start] = true}, {}
    local head = 1
    while queue[head] do
        local i, j, r = queue[head][1], queue[head][2], queue[head][3]
        head = head + 1
        if r == 0 and i >= 1 then reached[i .. ':' .. j] = true end
        for nr = -2, 2 do
            local ni, nj = i + STEP[nr][1], j + STEP[nr][2]
            local key = ni .. ':' .. nj .. ':' .. nr
            if math.abs(nr - r) <= 1 and ni <= FORWARD_MAX / FORWARD_STEP
                and math.abs(nj) <= LATERAL_BOUND and not seen[key] then
                seen[key] = true
                queue[#queue + 1] = {ni, nj, nr}
            end
        end
    end
    return function(forward, lateral)
        return reached[(forward / FORWARD_STEP) .. ':' .. (lateral / LATERAL_STEP)] == true
    end
end
bridge.reachable_set = reachable_set

-- Landings that need a loop (not forward-reachable) rank after all others.
-- Shortest span first, then nearest to the endpoint, then lateral, x and z.
-- Direct candidates always rank first.
local function ranks(a, c, loop)
    if (a.kind == 'direct') ~= (c.kind == 'direct') then return a.kind == 'direct' end
    local la, lc = loop[a] == true, loop[c] == true
    if la ~= lc then return lc end
    if a.span ~= c.span then return a.span < c.span end
    local da, dc = distance2(a), distance2(c)
    if da ~= dc then return da < dc end
    if a.lateral ~= c.lateral then return a.lateral < c.lateral end
    if a.landing.x ~= c.landing.x then return a.landing.x < c.landing.x end
    return a.landing.z < c.landing.z
end

-- Direct site: the verified cardinal seam must have a full cobble cap at row 1
-- and no surface beyond it, as in dock discovery. Returns the seam direction.
local function direct_direction(endpoint, patch)
    local d = type(patch) == 'table' and DIRECT[patch.heading]
    if not d or type(patch.endpoint) ~= 'table' or patch.endpoint.x ~= endpoint.x
        or patch.endpoint.y ~= endpoint.y or patch.endpoint.z ~= endpoint.z
        or type(patch.surfaces) ~= 'table' or type(patch.preserved) ~= 'table' then return nil end
    local dx, dz = d[1], d[2]
    local lx, lz = -dz, dx
    local fronts, nodes = {}, {}
    for _, p in ipairs(patch.preserved) do
        if type(p) == 'table' then nodes[tostring(p.x) .. ':' .. tostring(p.y) .. ':' .. tostring(p.z)] = p end
    end
    for _, p in ipairs(patch.surfaces) do
        if type(p) ~= 'table' or not integer(p.x) or not integer(p.y) or not integer(p.z) then return nil end
        local row = (p.x - endpoint.x) * dx + (p.z - endpoint.z) * dz
        local side = (p.x - endpoint.x) * lx + (p.z - endpoint.z) * lz
        if row > 1 then return nil end
        if row == 1 and math.abs(side) <= 1 then
            local n = nodes[p.x .. ':' .. p.y .. ':' .. p.z]
            if p.y ~= endpoint.y or not n or not materials.is_road_full(n.name) or (n.param2 or 0) ~= 0 then return nil end
            fronts[side] = true
        end
    end
    if fronts[-1] and fronts[0] and fronts[1] then return dx, dz, patch.heading end
    return nil
end

-- Create one bridge job for a growth cycle. Arguments follow dock_candidates.new
-- with two additions: the cycle token may come from dock_candidates.new_cycle(),
-- and the bridge_geometry module is passed as the final argument.
function bridge.new(terrain, endpoint, outward, access, classify, has_timer, cycle, patch, geometry)
    if type(geometry) ~= 'table' or type(geometry.footprints) ~= 'function'
        or type(geometry.evidence) ~= 'function' or type(geometry.direct_join) ~= 'function' then
        return fail('missing bridge geometry')
    end
    if type(terrain) ~= 'table' or type(terrain.bounds) ~= 'table' or type(terrain.owner) ~= 'string'
        or type(endpoint) ~= 'table' or not integer(endpoint.x) or not integer(endpoint.y) or not integer(endpoint.z)
        or type(outward) ~= 'table' or type(outward.x) ~= 'number' or type(outward.z) ~= 'number'
        or outward.x ~= outward.x or outward.z ~= outward.z or math.abs(outward.x) == math.huge or math.abs(outward.z) == math.huge
        or (outward.x == 0 and outward.z == 0) or type(access) ~= 'table'
        or type(access.get_node) ~= 'function' or type(access.has_metadata) ~= 'function'
        or type(access.is_protected) ~= 'function' or type(access.get_natural_light) ~= 'function'
        or type(classify) ~= 'function' or type(has_timer) ~= 'function' or type(cycle) ~= 'table' then
        return fail('missing discovery dependencies')
    end
    local shared = cycles[cycle]
    if not shared then shared = {cache = {}, observations = 0}; cycles[cycle] = shared end
    if shared.active then return fail('discovery cycle already has an active job') end
    local b = copy(terrain.bounds)
    for _, k in ipairs(BOUNDS) do if not integer(b[k]) then return fail('invalid coverage') end end
    if b.min_x > b.max_x or b.min_y > b.max_y or b.min_z > b.max_z then return fail('invalid coverage') end
    if shared.bounds then
        if shared.owner ~= terrain.owner or shared.access ~= access or shared.classify ~= classify
            or shared.has_timer ~= has_timer then
            return fail('discovery cycle dependencies changed')
        end
        for _, k in ipairs(BOUNDS) do
            if shared.bounds[k] ~= b[k] then shared.cache = {}; break end
        end
        shared.bounds = b
    else
        shared.bounds, shared.owner, shared.access, shared.classify, shared.has_timer = b, terrain.owner, access, classify, has_timer
    end

    -- Routed direction follows dock discovery: larger axis magnitude, X on ties.
    local dx, dz, heading
    if math.abs(outward.x) >= math.abs(outward.z) then
        dx = outward.x > 0 and 1 or -1; dz = 0; heading = dx == 1 and 0 or 4
    else
        dx = 0; dz = outward.z > 0 and 1 or -1; heading = dz == 1 and 2 or 6
    end
    local lx, lz = -dz, dx
    local sites = {}
    local pdx, pdz, pheading = direct_direction(endpoint, patch)
    if pdx then
        sites[#sites + 1] = {x = endpoint.x, z = endpoint.z, forward = 0, lateral = 0, direct = true,
            dx = pdx, dz = pdz, heading = pheading}
    end
    -- Computed once per job. Without a valid seam heading every landing is reachable.
    local reachable = (type(patch) == 'table' and reachable_set(patch.heading, heading)) or function() return true end
    for forward = FORWARD_MIN, FORWARD_MAX, FORWARD_STEP do
        for lateral = -LATERAL_MAX, LATERAL_MAX, LATERAL_STEP do
            sites[#sites + 1] = {x = endpoint.x + dx * forward + lx * lateral, z = endpoint.z + dz * forward + lz * lateral,
                forward = forward, lateral = lateral, direct = false, dx = dx, dz = dz, heading = heading,
                needs_loop = not reachable(forward, lateral)}
        end
    end

    local state = {status = 'running', metrics = {sites = 0, observations = 0, rejections = {}}, candidates = {}}
    local loop = {}
    local cache = shared.cache
    shared.active = true

    -- Reads one node. A fresh read costs one observation and yields 'read' before
    -- the access call; a cached lookup yields a work unit. Nil means unknown,
    -- unclassifiable or outside the coverage, and fails the site closed.
    local function node(x, y, z)
        if x < b.min_x or x > b.max_x or y < b.min_y or y > b.max_y or z < b.min_z or z > b.max_z then return nil end
        local id = x .. ':' .. y .. ':' .. z
        local hit = cache[id]
        if hit ~= nil then coroutine.yield('work'); return hit or nil end
        if shared.observations >= BRIDGE_MAX_OBSERVATIONS then error('observation_budget: bridge observation budget exhausted',0) end
        coroutine.yield('read')
        state.metrics.observations = state.metrics.observations + 1
        shared.observations = shared.observations + 1
        local rec = nil
        local p = {x = x, y = y, z = z}
        local ok, n = pcall(access.get_node, p)
        if ok and type(n) == 'table' and type(n.name) == 'string' then
            local mok, m = pcall(access.has_metadata, p)
            local pok, pr = pcall(access.is_protected, p, terrain.owner)
            local tok, t = pcall(has_timer, p)
            if mok and type(m) == 'boolean' and pok and type(pr) == 'boolean' and tok and type(t) == 'boolean' then
                local cok, c = pcall(classify, n, m)
                if cok and type(c) == 'table' and c.kind ~= nil and c.kind ~= 'unknown' then
                    rec = {x = x, y = y, z = z, name = n.name, param2 = n.param2 or 0, kind = c.kind,
                        material = c.material, has_metadata = m, protected = pr, has_timer = t}
                end
            end
        end
        cache[id] = rec or false
        return rec
    end

    -- Natural daylight at the column top, memoized per column. Not an observation.
    local function light(x, z)
        local id = 'light:' .. x .. ':' .. z
        coroutine.yield('work')
        local hit = cache[id]
        if hit == nil then
            local ok, v = pcall(access.get_natural_light, {x = x, y = b.max_y, z = z}, 0.5)
            hit = ok and v == 15
            cache[id] = hit
        end
        return hit
    end

    -- Walk outward from the landing one row at a time. The first row where the
    -- three far-bank nodes are natural ground at deck_y (with air above) is the
    -- far row F. Any other row is a deck row and must satisfy the crossing rule.
    -- Every failure ends this site only. Returns a validated candidate or nil.
    local function no(reason)
        local r = state.metrics.rejections
        r[reason] = (r[reason] or 0) + 1
    end

    local function walk(site)
        local sdx, sdz = site.dx, site.dz
        local Lx, Lz = site.x, site.z
        local deck_y = site.direct and endpoint.y or nil
        if not site.direct then
            for y = endpoint.y + ROUTED_HEIGHT_RANGE, endpoint.y - ROUTED_HEIGHT_RANGE, -1 do
                local n = node(Lx, y, Lz)
                if not n then return no('landing unknown') end
                if n.kind == 'natural' then deck_y = y; break end
                if n.kind ~= 'air' and n.kind ~= 'replaceable' then return no('landing blocked') end
            end
            if not deck_y then return no('landing has no ground') end
            -- The landing surface must be open above: a plateau or cliff rising
            -- at deck_y+1 is not a level approach. This read counts as an observation.
            local above = node(Lx, deck_y + 1, Lz)
            if not above or (above.kind ~= 'air' and above.kind ~= 'replaceable') or above.protected then return no('landing not open above') end
        end
        if deck_y - 4 < b.min_y or deck_y + 4 > b.max_y then return no('outside window') end

        local function cell(row, side, dy)
            return node(Lx + sdx * row - sdz * side, deck_y + dy, Lz + sdz * row + sdx * side)
        end
        local obs, seen = {}, {}
        local function use(n)
            local id = n.x .. ':' .. n.y .. ':' .. n.z
            if not seen[id] then seen[id] = true; obs[#obs + 1] = observation(n) end
        end
        -- Deck columns need an open sky: air from deck_y+4 to the window top,
        -- and natural daylight at the top.
        local function open_column(row, side)
            local x, z = Lx + sdx * row - sdz * side, Lz + sdz * row + sdx * side
            for y = deck_y + 4, b.max_y do
                local n = node(x, y, z)
                if not n or n.kind ~= 'air' then return false end
                use(n)
            end
            return light(x, z)
        end

        -- Ragged banks: natural ground at deck_y in a lane is a deck column when it
        -- continues from the near bank or reaches the far bank (bridge_geometry).
        -- The sky check is the costliest read, so it waits until the site is otherwise sound.
        local columns = {}
        local track = geometry.ground_tracker()
        local far_row
        for row = 2, geometry.MAX_SPAN + 2 do
            if row >= 3 and not track.leading() then
                local far = true
                for side = -1, 1 do
                    local g, a = cell(row, side, 0), cell(row, side, 1)
                    if not g or not a then return no('unknown node') end
                    if g.kind ~= 'natural' or (a.kind ~= 'air' and a.kind ~= 'replaceable') then far = false end
                    use(g); use(a)
                end
                if far then far_row = row; break end
            end
            -- A row past the span limit that is not far bank is too wide a gap.
            if row > geometry.MAX_SPAN + 1 then return no('too wide') end
            -- Read deck_y first, so a row that is all ground or an isolated ground
            -- run ends the site before the taller columns are read.
            local ground, center_open = {}, false
            for side = -1, 1 do
                local n = cell(row, side, 0)
                if not n then return no('unknown node') end
                if n.kind == 'natural' then ground[side] = true
                elseif n.kind ~= 'air' and n.kind ~= 'replaceable' then return no('deck row blocked') end
            end
            local tok, treason = track(ground)
            if not tok then return no(treason) end
            for side = -1, 1 do
                for dy = 0, 3 do
                    local n = cell(row, side, dy)
                    if not n or (n.kind ~= 'air' and n.kind ~= 'replaceable' and not (dy == 0 and ground[side]))
                        or n.protected or n.has_metadata or n.has_timer then return no('headroom blocked') end
                    use(n)
                end
                local s = cell(row, side, -1)
                if not s or (s.kind ~= 'air' and s.kind ~= 'water' and s.kind ~= 'natural'
                    and s.kind ~= 'replaceable') then return no('support invalid') end
                use(s)
                for dy = 2, 4 do
                    local l = cell(row, side, -dy)
                    if not l or is_lava(l.name) then return no('lava below') end
                    use(l)
                end
                columns[#columns + 1] = {row, side}
                if side == 0 then center_open = s.kind == 'air' or s.kind == 'water' end
            end
            track.cross(ground, center_open)
            for _, side in ipairs({-2, 2}) do
                for dy = 0, 1 do
                    local q = cell(row, side, dy)
                    if not q or is_liquid(q) then return no('liquid beside deck') end
                    use(q)
                end
            end
        end
        if not far_row then return no('no far bank') end
        if not track.crossed() then return no('no gap beneath') end
        for _, c in ipairs(columns) do
            if not open_column(c[1], c[2]) then return no('no open sky') end
        end

        local span = far_row - 2
        local cand = {version = 1, kind = site.direct and 'direct' or 'routed', material = 'mcl_core:wood', width = 3,
            deck_start_row = 2, deck_y = deck_y, landing = {x = Lx, y = deck_y, z = Lz},
            direction = {x = sdx, z = sdz}, heading = site.heading, length = span, span = span,
            forward = site.forward, lateral = site.lateral, observations = obs}
        if site.direct and not geometry.direct_join(cand, patch) then return no('direct join') end
        if not geometry.evidence(cand, b, classify) then return no('evidence') end
        return cand
    end

    local co = coroutine.create(function()
        for _, site in ipairs(sites) do
            coroutine.yield('work')
            state.metrics.sites = state.metrics.sites + 1
            local cand = walk(site)
            if cand then
                state.candidates[#state.candidates + 1] = cand
                loop[cand] = site.needs_loop
            end
        end
        table.sort(state.candidates, function(a, c) return ranks(a, c, loop) end)
        for i = #state.candidates, MAX_RESULTS + 1, -1 do state.candidates[i] = nil end
        state.status = 'succeeded'
    end)

    function state:step(max_work)
        if self.status ~= 'running' then return self end
        if not integer(max_work) or max_work < 1 then
            self.status = 'failed'; self.error = {code = 'invalid_config', reason = 'invalid slice'}
        else
            for _ = 1, max_work do
                local ok, why = coroutine.resume(co)
                if not ok then
                                self.status = 'failed'
                    self.error = {code = tostring(why):find('observation_budget', 1, true) and 'observation_budget' or 'inspection_failed',
                        reason = tostring(why)}
                    break
                end
                if coroutine.status(co) == 'dead' then break end
            end
        end
        if self.status ~= 'running' then
            if self.status == 'failed' then self.candidates = {}; shared.cache = {} end
            shared.active = false
        end
        return self
    end

    function state:cancel()
        if self.status == 'running' then
            self.status = 'failed'; self.error = {code = 'cancelled', reason = 'discovery cancelled'}
            -- A suspended site may be incomplete; never reuse it.
            self.candidates = {}
            shared.cache = {}
            shared.active = false
        end
        return self
    end
    return state
end

return bridge
