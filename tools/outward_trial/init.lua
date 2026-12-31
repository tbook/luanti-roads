-- SPDX-License-Identifier: GPL-3.0-or-later
-- Engine trial of the four-direction outward roads (#74 T7). Installed only in a scratch
-- world by tools/outward_trial/run.py, together with the real Towns mod and this Roads checkout.
--
-- Towns builds a real medieval settlement through its production first-touch coordinator. A
-- scripted player stands near it (no client is involved), then either the automatic path
-- (setting roads_outward_automatic, mode "auto") or the manual command (mode "manual":
-- /roads_outward list, then /roads_outward all) builds the roads through the real service.
-- Mode "paths" runs the manual command first, then /roads_outward paths (local paths, #249) and
-- inspects each path against the real nodes: length, whether the walk reaches a main road,
-- node types, headroom and width.
-- Afterwards each served direction is inspected against the real nodes. The Towns footprint
-- (outline or core, and structures rectangles) is hashed node by node before and after, so any change to
-- town nodes is reported. Result: <world>/outward-trial.json. Exit status through the file only.
local MODE = core.settings:get("roads_trial_mode") or "auto"
local MAX_CELLS = tonumber(core.settings:get("roads_trial_max_cells")) or 12
local CELL_WAIT = tonumber(core.settings:get("roads_trial_cell_wait")) or 240
local ROAD_WAIT = tonumber(core.settings:get("roads_trial_road_wait")) or 900
local MIN_EXITS = tonumber(core.settings:get("roads_trial_min_exits")) or 3
-- Re-run only /roads_outward paths in a world that already has its main roads (kept from an earlier run).
local PATHS_ONLY = core.settings:get_bool("roads_trial_paths_only", false)
-- Restart trial: stop the server once the first local path is being planned (part 1), start it again on the
-- same world with roads_trial_resume (part 2), which carries on with the settlement part 1 reported.
local STOP_IN_PATHS = tonumber(core.settings:get("roads_trial_stop_in_paths")) or 0
local RESUME = core.settings:get_bool("roads_trial_resume", false)
local OUT = core.get_worldpath() .. "/outward-trial.json"
local NAME = "trialplayer"
local report = {mode = MODE, cells = {}, errors = {}, log = {}}

local function say(text)
	report.log[#report.log + 1] = text
	core.log("action", "[roads_outward_trial] " .. text)
end
local function write_report(status)
	report.status = status
	local f = assert(io.open(OUT, "w"))
	f:write(core.write_json(report, true))
	f:close()
end
local function fail(message)
	report.errors[#report.errors + 1] = message
	core.log("error", "[roads_outward_trial] " .. message)
end
local function finish(status)
	write_report(status)
	core.request_shutdown("trial finished", false, 0)
end

if type(towns_api) ~= "table" or type(country_roads) ~= "table" then
	fail("towns_api or country_roads is not defined")
	return finish("fail")
end

-- Scripted player: the only thing Roads reads is position, properties, hp and name.
local fake = {pos = {x = 0, y = 10, z = 0}, present = false}
local player = {}
function player:get_pos() return {x = fake.pos.x, y = fake.pos.y, z = fake.pos.z} end
function player:get_properties() return {collisionbox = {-0.3, 0.0, -0.3, 0.3, 1.7, 0.3}} end
function player:get_hp() return 20 end
function player:get_player_name() return NAME end
-- Only Roads sees the scripted player: other mods iterate connected players and call methods
-- a stand-in cannot honour. The caller is identified by its source file.
local real_connected, real_by_name = core.get_connected_players, core.get_player_by_name
local function from_roads()
	local info = debug.getinfo(3, "S")
	local source = info and info.source or ""
	local base = core.get_modpath("country_roads")
	return base ~= nil and source:find(base, 1, true) ~= nil
end
core.get_connected_players = function()
	if fake.present and from_roads() then return {player} end
	return real_connected()
end
core.get_player_by_name = function(name)
	if fake.present and name == NAME and from_roads() then return player end
	return real_by_name(name)
end

local function as_towns(fn, ...)
	local saved = core.get_current_modname
	core.get_current_modname = function() return "towns" end
	local res = {pcall(fn, ...)}
	core.get_current_modname = saved
	if not res[1] then error(res[2], 0) end
	return unpack(res, 2)
end
local function chunk_of(v) return -32 + 80 * math.floor((v + 32) / 80) end
local function emerge(minp, maxp, callback)
	core.emerge_area(minp, maxp, function(_, _, remaining) if remaining == 0 then callback() end end)
end
local function wait_idle(limit, done)
	local started = core.get_us_time()
	local function poll()
		local elapsed = (core.get_us_time() - started) / 1000000
		local w = towns_api.writer()
		if w == nil then return done(true, elapsed) end
		if elapsed >= limit then return done(false, elapsed, w) end
		core.after(1, poll)
	end
	poll()
end
local function command(text, param)
	local def = core.registered_chatcommands[text]
	if not def then return false, "command missing" end
	local ok, a, b = pcall(def.func, NAME, param or "")
	if not ok then return false, "error: " .. tostring(a) end
	return a, b
end

------------------------------------------------------------------ geometry helpers
local VEC = {N = {x = 0, z = 1}, E = {x = 1, z = 0}, S = {x = 0, z = -1}, W = {x = -1, z = 0}}
local function letter(v)
	for L, d in pairs(VEC) do if v and d.x == v.x and d.z == v.z then return L end end
end
local function angle_between(a, b) -- degrees, unsigned
	local dot, cross = a.x * b.x + a.z * b.z, a.x * b.z - a.z * b.x
	return math.abs(math.deg(math.atan2(cross, dot)))
end
local function inside(rects, x, z)
	for _, r in ipairs(rects) do
		if x >= r.x1 and x <= r.x2 and z >= r.z1 and z <= r.z2 then return true end
	end
	return false
end

-- Town footprint: published outline (or core when absent) and structure rectangles, vertical range from exclusions().
local function footprint(s)
	local rects = {}
	for _, r in ipairs(s.outline or {s.core}) do rects[#rects + 1] = r end
	for _, r in ipairs(s.structures or {}) do rects[#rects + 1] = r end
	local y1, y2 = s.center.y - 12, s.center.y + 40
	return rects, y1, y2
end

local function load_rect(r, y1, y2)
	core.load_area({x = r.x1, y = y1, z = r.z1}, {x = r.x2, y = y2, z = r.z2})
end

-- Hash and per-node snapshot of the town footprint: name and param2 for every node.
local function snapshot(rects, y1, y2)
	local snap, n = {}, 0
	local seen = {}
	for _, r in ipairs(rects) do
		load_rect(r, y1, y2)
		for x = r.x1, r.x2 do for z = r.z1, r.z2 do
			local key = x .. "," .. z
			if not seen[key] then
				seen[key] = true
				local col = {}
				for y = y1, y2 do
					local node = core.get_node({x = x, y = y, z = z})
					col[#col + 1] = node.name .. "/" .. node.param2
				end
				snap[key] = table.concat(col, ";")
				n = n + 1
			end
		end end
	end
	return {columns = snap, count = n, y1 = y1, y2 = y2}
end
local function compare(snap, rects)
	local changed_columns, nodes, samples, tally = 0, 0, {}, {}
	for _, r in ipairs(rects) do load_rect(r, snap.y1, snap.y2) end
	for key, was in pairs(snap.columns) do
		local x, z = key:match("^(-?%d+),(-?%d+)$")
		x, z = tonumber(x), tonumber(z)
		local col = {}
		for y = snap.y1, snap.y2 do
			local node = core.get_node({x = x, y = y, z = z})
			col[#col + 1] = node.name .. "/" .. node.param2
		end
		local now = table.concat(col, ";")
		if now ~= was then
			changed_columns = changed_columns + 1
			local a, b = {}, {}
			for t in was:gmatch("[^;]+") do a[#a + 1] = t end
			for t in now:gmatch("[^;]+") do b[#b + 1] = t end
			for i = 1, #a do
				if a[i] ~= b[i] then
					nodes = nodes + 1
					local pair = a[i]:gsub("/%d+$", "") .. " -> " .. b[i]:gsub("/%d+$", "")
					tally[pair] = (tally[pair] or 0) + 1
					if #samples < 12 then samples[#samples + 1] = {x = x, y = snap.y1 + i - 1, z = z, was = a[i], now = b[i]} end
				end
			end
		end
	end
	return {changed_columns = changed_columns, changed_nodes = nodes, columns = snap.count, by_change = tally, samples = samples}
end

------------------------------------------------------------------ road inspection
local ROAD = {["mcl_core:cobble"] = 1, ["mcl_stairs:stair_cobble"] = 1, ["mcl_stairs:slab_cobble"] = 1,
	["mcl_stairs:stair_cobble_top"] = 1, ["mcl_stairs:slab_cobble_top"] = 1}
local adapter = dofile(core.get_modpath("country_roads") .. "/src/towns_adapter.lua")
local towns_adapt = adapter.new(function() return towns_api end, function() return core.get_us_time() / 1e6 end)

-- Highest road node (cobble family) of a column in [y0, y1] and its walking height.
local function road_height(x, z, y0, y1)
	for y = y1, y0, -1 do
		local name = core.get_node({x = x, y = y, z = z}).name
		if ROAD[name] then return y + (name:find("slab", 1, true) and 0.5 or 1), y end
	end
end

-- Breadth-first walk over road columns (4-neighbours, step <= 1 node) from the exit's
-- inner columns to any column within 2 nodes of the centreline end.
local function walk(desc, centerline)
	local d = desc.direction
	local starts, seen, queue = {}, {}, {}
	local y0, y1 = desc.anchor.y - 6, desc.anchor.y + 24
	for _, c in ipairs(desc.columns or {}) do
		local x, z = c.x + d.x * (desc.length - 1), c.z + d.z * (desc.length - 1)
		local h = road_height(x, z, y0, y1)
		if h then queue[#queue + 1] = {x, z, h}; seen[x .. "," .. z] = true end
	end
	if #queue == 0 then return {reached = false, reason = "no exit surface", visited = 0} end
	local goal = centerline[#centerline]
	local head, visited = 1, 0
	local minx, maxx, minz, maxz = 1e9, -1e9, 1e9, -1e9
	for _, p in ipairs(centerline) do
		minx, maxx = math.min(minx, p.x), math.max(maxx, p.x); minz, maxz = math.min(minz, p.z), math.max(maxz, p.z)
	end
	minx, maxx, minz, maxz = minx - 12, maxx + 12, minz - 12, maxz + 12
	while queue[head] do
		local x, z, h = unpack(queue[head]); head = head + 1; visited = visited + 1
		if math.abs(x - goal.x) <= 2 and math.abs(z - goal.z) <= 2 then
			return {reached = true, visited = visited}
		end
		for _, n in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
			local nx, nz = x + n[1], z + n[2]
			local key = nx .. "," .. nz
			if not seen[key] and nx >= minx and nx <= maxx and nz >= minz and nz <= maxz then
				local nh = road_height(nx, nz, math.floor(h) - 3, math.floor(h) + 3)
				if nh and math.abs(nh - h) <= 1 then
					seen[key] = true
					queue[#queue + 1] = {nx, nz, nh}
				end
			end
		end
	end
	return {reached = false, visited = visited}
end

-- Local paths (#249): grass path blocks plus cobble stairs and slabs, walked in both directions
-- like tests/track_walk.lua (heights in half nodes; a stair's param2 points at its high half).
local PATHY = {["mcl_core:grass_path"] = "full", ["mcl_stairs:stair_cobble"] = "stair", ["mcl_stairs:slab_cobble"] = "slab",
	["mcl_core:cobble"] = "full"}
local FACING = {[1] = {1, 0}, [0] = {0, 1}, [3] = {-1, 0}, [2] = {0, -1}}
local function surface_at(x, z, y0, y1)
	for y = y1, y0, -1 do
		local node = core.get_node({x = x, y = y, z = z})
		local kind = PATHY[node.name]
		if kind then return {x = x, y = y, z = z, kind = kind, param2 = node.param2, name = node.name} end
	end
end
local function half_height(c, sx, sz)
	if c.kind == "full" then return 2 * c.y + 1 end
	if c.kind == "slab" then return 2 * c.y end
	local f = FACING[c.param2 % 4]
	return 2 * c.y + ((sx * f[1] + sz * f[2]) > 0 and 1 or 0)
end
local function can_step(a, b)
	local dx, dz = b.x - a.x, b.z - a.z
	for _, s in ipairs({-1, 1}) do
		local ax, az, bx, bz
		if dx ~= 0 then ax, az, bx, bz = dx, s, -dx, s else ax, az, bx, bz = s, dz, s, -dz end
		if math.abs(half_height(a, ax, az) - half_height(b, bx, bz)) > 1 then return false end
	end
	return true
end

local function inspect_path(op, settlement)
	local item = {op_id = op.op_id, exit_id = op.exit_id, state = op.state, writes = op.writes,
		error = op.error and (tostring(op.error.code) .. ": " .. tostring(op.error.reason)) or nil}
	-- Destination kinds (#250): in the order tried, the one built to, and the outcome of each search.
	item.candidates = {}
	for i, c in ipairs(op.candidates or {}) do item.candidates[i] = {dest = c.dest or "road", x = c.x, z = c.z, rect = c.rect} end
	item.attempts = {}
	for i, a in ipairs(op.attempts or {}) do
		item.attempts[i] = {dest = a.target and a.target.dest or "road", outcome = a.outcome, reason = a.reason}
	end
	local road = op.road
	local rect = road and road.requested_target and road.requested_target.dest == "building" and road.requested_target.rect or nil
	item.destination = road and road.requested_target and (road.requested_target.dest or "road") or nil
	local function in_rect(x, z) return rect and x >= rect.x1 and x <= rect.x2 and z >= rect.z1 and z <= rect.z2 end
	if not road then return item end
	local desc = towns_adapt:exit(settlement, op.exit_id)
	if not desc then item.problem = "exit descriptor missing"; return item end
	local d, line = desc.direction, road.centerline
	item.length, item.metrics, item.write_count = #line, road.metrics, road.write_count
	item.exit = {source = desc.source, width = #(desc.columns or {}), length = desc.length, anchor = desc.anchor}
	item.start, item.finish = line[1], line[#line]
	local x1, x2, z1, z2 = 1e9, -1e9, 1e9, -1e9
	for _, p in ipairs(line) do x1, x2, z1, z2 = math.min(x1, p.x), math.max(x2, p.x), math.min(z1, p.z), math.max(z2, p.z) end
	x1, x2, z1, z2 = x1 - 12, x2 + 12, z1 - 12, z2 + 12
	core.load_area({x = x1, y = desc.anchor.y - 30, z = z1}, {x = x2, y = desc.anchor.y + 30, z = z2})
	-- Row L - 1 of the ramp is where a player stands before the path.
	local ramp = {}
	for n = 0, desc.length - 1 do
		for _, c in ipairs(desc.columns) do ramp[(c.x + d.x * n) .. "," .. (c.z + d.z * n)] = n end
	end
	local queue, seen, head = {}, {}, 1
	for _, c in ipairs(desc.columns) do
		local x, z = c.x + d.x * (desc.length - 1), c.z + d.z * (desc.length - 1)
		local ry = desc.profile[desc.length].y
		local s = surface_at(x, z, ry - 2, ry + 2)
		if s then queue[#queue + 1] = s; seen[x .. "," .. z] = true end
	end
	-- Only cells within one node of the centreline count for the node tally and the step check.
	local near = {}
	for _, p in ipairs(line) do
		for dx = -1, 1 do for dz = -1, 1 do near[(p.x + dx) .. "," .. (p.z + dz)] = true end end
	end
	local names, visited, reached, worst = {}, 0, nil, nil
	while queue[head] do
		local c = queue[head]; head = head + 1; visited = visited + 1
		if c.name ~= "mcl_core:cobble" and near[c.x .. "," .. c.z] then names[c.name] = (names[c.name] or 0) + 1 end
		if c.name == "mcl_core:cobble" and not ramp[c.x .. "," .. c.z] and not reached and not rect then reached = {x = c.x, y = c.y, z = c.z} end
		if rect and not ramp[c.x .. "," .. c.z] and not reached then
			for _, n in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
				if in_rect(c.x + n[1], c.z + n[2]) then reached = {x = c.x, y = c.y, z = c.z}; break end
			end
		end
		if rect and in_rect(c.x, c.z) then item.path_node_inside_building = (item.path_node_inside_building or 0) + 1 end
		for _, n in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
			local nx, nz = c.x + n[1], c.z + n[2]
			local k = nx .. "," .. nz
			if not seen[k] and nx >= x1 and nx <= x2 and nz >= z1 and nz <= z2 and visited < 6000 then
				local s = surface_at(nx, nz, c.y - 2, c.y + 2)
				if s and math.abs(s.y - c.y) <= 1 then
					if can_step(c, s) and can_step(s, c) then
						seen[k] = true; queue[#queue + 1] = s
					elseif near[c.x .. "," .. c.z] and near[s.x .. "," .. s.z] then
						worst = worst or {from = {x = c.x, y = c.y, z = c.z, name = c.name}, to = {x = s.x, y = s.y, z = s.z, name = s.name}}
					end
				end
			end
		end
	end
	item.walk_visited, item.walk_reached_road, item.node_types, item.first_unwalkable_step = visited, reached, names, worst
	if rect then
		-- For a building the walk ends beside its rectangle, on ground within one node of the path's height.
		item.walk_reached_building, item.walk_reached_road = reached, nil
		item.path_node_inside_building = item.path_node_inside_building or 0
		local g = reached and core.get_node({x = reached.x, y = reached.y, z = reached.z}).name
		item.end_node = g
	end
	-- Every centreline cell is a path node with three clear nodes above and a second path node beside it.
	local missing, blocked, narrow = 0, 0, 0
	local on_line = {}
	for _, p in ipairs(line) do on_line[p.x .. "," .. p.z] = true end
	for _, p in ipairs(line) do
		local s = surface_at(p.x, p.z, p.y - 2, p.y + 2)
		if not s or s.y ~= p.y then missing = missing + 1 end
		for dy = 1, 3 do
			if core.get_node({x = p.x, y = p.y + dy, z = p.z}).name ~= "air" then blocked = blocked + 1; break end
		end
		local wide = false
		for _, n in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
			local nx, nz = p.x + n[1], p.z + n[2]
			if not on_line[nx .. "," .. nz] then
				local b = surface_at(nx, nz, p.y - 1, p.y + 1)
				if b and b.y == p.y and b.name ~= "mcl_core:cobble" then wide = true end
			end
		end
		if not wide then narrow = narrow + 1 end
	end
	item.cells_without_path_node, item.cells_without_headroom, item.cells_without_second_lane = missing, blocked, narrow
	return item
end

local function inspect_op(op, settlement, rects)
	local item = {op_id = op.op_id, exit_id = op.exit_id, state = op.state, writes = op.writes,
		assigned = op.policy and op.policy.assigned and letter(op.policy.assigned) or nil,
		error = op.error and (tostring(op.error.code) .. ": " .. tostring(op.error.reason)) or nil}
	if op.attempts then
		item.attempts = {}
		for i, a in ipairs(op.attempts) do
			item.attempts[i] = {target = a.target, outcome = a.outcome or a.state, reason = a.reason or (a.error and a.error.code)}
		end
	end
	local road = op.road
	if not road then return item end
	local desc = towns_adapt:exit(settlement, op.exit_id)
	if not desc then item.problem = "exit descriptor missing"; return item end
	local d = desc.direction
	item.exit = {source = desc.source, direction = letter(d), anchor = desc.anchor, length = desc.length, width = #(desc.columns or {})}
	item.metrics = road.metrics
	item.requested_target, item.resolved_target = road.requested_target, road.resolved_target
	local line = road.centerline
	do
		local x1, x2, z1, z2 = 1e9, -1e9, 1e9, -1e9
		for _, p in ipairs(line) do
			x1, x2, z1, z2 = math.min(x1, p.x), math.max(x2, p.x), math.min(z1, p.z), math.max(z2, p.z)
		end
		x1, x2, z1, z2 = math.min(x1, desc.anchor.x) - 16, math.max(x2, desc.anchor.x) + 16, math.min(z1, desc.anchor.z) - 16, math.max(z2, desc.anchor.z) + 16
		core.load_area({x = x1, y = desc.anchor.y - 40, z = z1}, {x = x2, y = desc.anchor.y + 40, z = z2})
	end
	item.centerline_nodes, item.start, item.terminal = #line, line[1], line[#line]
	-- Heading of the first edges against the exit's outward direction.
	local function dir_of(a, b) return {x = b.x - a.x, z = b.z - a.z} end
	local first = dir_of(line[1], line[math.min(#line, 2)])
	item.first_edge_deviation = (first.x ~= 0 or first.z ~= 0) and angle_between(first, d) or nil
	local worst, inside_count, first_out, turn_at = 0, 0, nil, nil
	for i = 1, #line - 1 do
		local seg = dir_of(line[i], line[i + 1])
		if seg.x ~= 0 or seg.z ~= 0 then
			local dev = angle_between(seg, d)
			if inside(rects, line[i].x, line[i].z) then
				inside_count = inside_count + 1
				worst = math.max(worst, dev)
			elseif not first_out then
				first_out = i
			end
			if not turn_at and dev > 45.5 then turn_at = i end
		end
	end
	item.nodes_inside_footprint = inside_count
	item.max_deviation_inside_footprint = worst
	item.first_node_outside_footprint = first_out
	item.first_node_over_45_deg_from_gate = turn_at
	item.turn_start_inside_footprint = turn_at ~= nil and inside(rects, line[turn_at].x, line[turn_at].z) or nil
	-- Net displacement against the gate heading and the assigned cardinal direction.
	local net = dir_of(line[1], line[#line])
	item.net_displacement = net
	item.net_angle_from_gate = angle_between(net, d)
	if item.assigned then item.net_angle_from_assigned = angle_between(net, VEC[item.assigned]) end
	-- Real nodes: every centreline column carries a road node and a breadth-first walk connects.
	local missing = 0
	for _, p in ipairs(line) do
		if not road_height(p.x, p.z, p.y - 3, p.y + 3) then missing = missing + 1 end
	end
	item.centerline_columns_without_road_node = missing
	item.walk = walk(desc, line)
	return item
end

------------------------------------------------------------------ run
local function exit_dump(s)
	local list = {}
	for _, e in ipairs(s.exits) do
		local desc = towns_adapt:exit(s, e.id)
		list[#list + 1] = {id = e.id, source = e.source or (desc and desc.source), direction = letter(e.direction),
			length = e.length, width = #e.columns, first = e.columns[1], profile_first = e.profile[1]}
	end
	return list
end

local function collect(settlement, rects, snap)
	report.final = {}
	-- What Towns excludes at the first column beyond each exit (the seam row the connector needs).
	report.final.exit_probe = {}
	for _, e in ipairs(settlement.exits) do
		local desc = towns_adapt:exit(settlement, e.id)
		if desc then
			local d = desc.direction
			local x, z = desc.anchor.x + d.x * desc.length, desc.anchor.z + d.z * desc.length
			local list = towns_api.exclusions({x1 = x, z1 = z, x2 = x, z2 = z}) or {}
			local kinds = {}
			for _, item in ipairs(list) do kinds[#kinds + 1] = item.kind .. ":" .. item.id .. ":" .. tostring(item.state) end
			report.final.exit_probe[e.id] = {seam_column = {x = x, z = z}, exclusions = kinds}
		end
	end
	local served, why = country_roads.outward:served(settlement.id)
	report.final.served = served
	report.final.served_error = why and tostring(why.reason) or nil
	report.final.operations = {}
	local seen = {}
	for _, L in ipairs({"N", "E", "S", "W"}) do
		local entry = served and served[L]
		if entry and not seen[entry.op_id] then
			seen[entry.op_id] = true
			local op = country_roads.outward:operation(entry.op_id)
			report.final.operations[#report.final.operations + 1] = op and inspect_op(op, settlement, rects) or {op_id = entry.op_id}
		end
	end
	-- Every operation of every exit (failed ones included): ids are <settlement>/<exit>#<n>.
	report.final.all_operations = {}
	for _, e in ipairs(settlement.exits) do
		for n = 1, 12 do
			local op = country_roads.outward:operation(settlement.id .. "/" .. e.id .. "#" .. n)
			if op then
				local item = {op_id = op.op_id, exit_id = op.exit_id, state = op.state, writes = op.writes,
					assigned = op.policy and letter(op.policy.assigned) or nil,
					relation = op.policy and op.policy.relation,
					error = op.error and (tostring(op.error.code) .. ": " .. tostring(op.error.reason)) or nil,
					targets = op.candidates, attempts = {}}
				for i, a in ipairs(op.attempts or {}) do
					item.attempts[i] = {target = a.target, outcome = a.outcome or a.state, reason = a.reason or (a.error and a.error.code)}
				end
				report.final.all_operations[#report.final.all_operations + 1] = item
			end
		end
	end
	if MODE == "paths" or MODE == "auto" then
		report.final.paths = {}
		for _, e in ipairs(settlement.exits) do
			for n = 1, 12 do
				local op = country_roads.outward:operation(settlement.id .. "/" .. e.id .. "#" .. n)
				if op and op.kind == "local_path" then report.final.paths[#report.final.paths + 1] = inspect_path(op, settlement) end
			end
		end
	end
	report.final.damage = compare(snap, rects)
	local _, text = command("roads_outward_auto", "status")
	report.final.auto_status = text
	local _, list_text = command("roads_outward", "list")
	report.final.list_after = list_text
	local _, status_text = command("roads_status", "")
	report.final.status_after = status_text
end

local function after_town(settlement)
	local rects, y1, y2 = footprint(settlement)
	-- Emerge the footprint and a margin so the snapshot sees generated nodes.
	local snap = snapshot(rects, y1, y2)
	report.settlement = {id = settlement.id, center = settlement.center, core = settlement.core, exits = exit_dump(settlement),
		structures = #(settlement.structures or {}), snapshot_columns = snap.count}
	say("settlement " .. settlement.id .. " with " .. #settlement.exits .. " exits; footprint snapshot " .. snap.count .. " columns")
	fake.pos = {x = settlement.center.x, y = settlement.center.y, z = settlement.center.z}
	fake.present = true
	local keys = {}
	for k, v in pairs(country_roads.outward) do keys[#keys + 1] = k .. ":" .. type(v) end
	table.sort(keys)
	say("country_roads.outward fields: " .. table.concat(keys, " "))
	fake.present = false
	fake.present = true
	local _, plan_text = command("roads_outward", "list")
	fake.present = false
	report.plan_before = plan_text
	say("plan before: " .. tostring(plan_text))
	local started = core.get_us_time()
	local idle_polls = 0
	local began = false
	if PATHS_ONLY then
		fake.present = true
		began = true
	elseif MODE == "manual" or MODE == "paths" then
		fake.present = true
		local ok, text = command("roads_outward", "all")
		report.manual_start = tostring(text)
		say("roads_outward all: " .. tostring(ok) .. " " .. tostring(text))
		began = ok
	else
		fake.present = true
		began = true
	end
	local function poll()
		local elapsed = (core.get_us_time() - started) / 1e6
		local active = country_roads.outward:status() or (country_roads.paths and country_roads.paths:status())
		local _, auto_text = command("roads_outward_auto", "status")
		local pending = MODE == "auto" and auto_text and tonumber(auto_text:match("(%d+)/%d+ pending")) or 0
		local served = country_roads.outward:served(settlement.id) or {}
		local count = 0
		for _ in pairs(served) do count = count + 1 end
		if STOP_IN_PATHS > 0 and not RESUME then
			local ps = country_roads.paths and country_roads.paths:status()
			if ps and ps.active then
				report.stopped_in = {op_id = ps.op_id, stage = ps.stage, exit_id = ps.exit_id, auto_status = auto_text}
				say("stopping the server while path " .. tostring(ps.op_id) .. " is " .. tostring(ps.stage))
				collect(settlement, rects, snap)
				return finish("restart")
			end
		end
		if active then idle_polls = 0 else idle_polls = idle_polls + 1 end
		local done
		if MODE == "auto" then done = (not active) and pending == 0 and idle_polls >= 5 and elapsed > 30
		else done = (not active) and idle_polls >= 5 end
		if began and done and MODE == "paths" and not report.paths_started then
			report.paths_started = true
			report.main_seconds = elapsed
			local ok, text = command("roads_outward", "paths")
			report.paths_start = tostring(text)
			say("roads_outward paths: " .. tostring(ok) .. " " .. tostring(text))
			idle_polls = 0
			if not ok then report.paths_done = true end
			return core.after(2, poll)
		end
		if began and done and MODE == "manual" and not report.extra_done then
			-- Extra major gates through "gate <id>", one at a time, after the four-direction run.
			report.extra_gates = report.extra_gates or {}
			local pending
			for _, e in ipairs(settlement.exits) do
				if not report.extra_gates[e.id] and (e.source == "wall_gatehouse" or e.source == "street")
						and country_roads.outward:eligibility(settlement.id, e.id) == "open" then
					pending = e.id; break
				end
			end
			if pending then
				local ok, text = command("roads_outward", "gate " .. pending)
				report.extra_gates[pending] = tostring(text)
				say("roads_outward gate " .. pending .. ": " .. tostring(ok) .. " " .. tostring(text))
				idle_polls = 0
			else
				report.extra_done = true
			end
			return core.after(2, poll)
		end
		if began and (done or elapsed > ROAD_WAIT) then
			report.road_seconds = elapsed
			report.timed_out = not done
			say(("roads finished after %.0f s, %d direction(s) with a road%s"):format(elapsed, count, done and "" or " (TIMED OUT)"))
			collect(settlement, rects, snap)
			return finish((#report.errors == 0 and not report.timed_out) and "done" or "fail")
		end
		core.after(2, poll)
	end
	core.after(2, poll)
end

local function all_cells()
	local seed = core.get_mapgen_setting("seed")
	local sites = assert(as_towns(dofile, towns.modpath .. "/src/auto_sites.lua").new(towns.auto_environment, {candidates = 9}))
	local list = assert(sites.lookup(seed, {x1 = -2600, z1 = -2600, x2 = 2600, z2 = 2600}))
	local cells, order = {}, {}
	for _, d in ipairs(list) do
		local k = d.cell.x .. ":" .. d.cell.z
		if not cells[k] then
			cells[k] = {cell = d.cell, center = d.center, dist = math.sqrt(d.center.x ^ 2 + d.center.z ^ 2), town_type = d.town_type}
			order[#order + 1] = cells[k]
		end
	end
	table.sort(order, function(a, b) return a.dist < b.dist end)
	return order
end

core.after(2, function()
	if RESUME then
		local f = assert(io.open(core.get_worldpath() .. "/outward-part1.json", "r"))
		local first = core.parse_json(f:read("*a")); f:close()
		local s = towns_api.settlement(first.settlement.id)
		if not s then fail("the settlement of part 1 is gone"); return finish("fail") end
		report.resumed_from = first.stopped_in
		return after_town(s)
	end
	local ok, cells = pcall(all_cells)
	if not ok then fail("cell lookup failed: " .. tostring(cells)); return finish("fail") end
	local index = 0
	local function next_cell()
		index = index + 1
		while cells[index] and cells[index].town_type ~= "medieval" do index = index + 1 end
		if index > MAX_CELLS or not cells[index] then
			fail("no settlement with at least " .. MIN_EXITS .. " exits was published in " .. (index - 1) .. " cells")
			return finish("fail")
		end
		local cell = cells[index]
		local center = cell.center
		local y = core.get_spawn_level(center.x, center.z) or 8
		local minp = {x = chunk_of(center.x), y = chunk_of(y), z = chunk_of(center.z)}
		local maxp = {x = minp.x + 79, y = minp.y + 79, z = minp.z + 79}
		local entry = {cell = cell.cell, center = center, town_type = cell.town_type}
		report.cells[#report.cells + 1] = entry
		say(("cell %d,%d: emerging"):format(cell.cell.x, cell.cell.z))
		emerge(minp, maxp, function()
			wait_idle(CELL_WAIT, function(idle, elapsed)
				entry.idle, entry.waited_s = idle, elapsed
				local list = towns_api.settlements(center, 1024) or {}
				for _, listed in ipairs(list) do
					local s = towns_api.settlement(listed.id)
					if s and s.town_type == "medieval" and #s.exits >= MIN_EXITS and idle and not report.settlement then
						entry.settlement = s.id
						return after_town(s)
					end
				end
				entry.settlements_listed = #list
				write_report("running")
				next_cell()
			end)
		end)
	end
	next_cell()
end)
