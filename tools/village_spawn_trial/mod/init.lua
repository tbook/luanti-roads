-- SPDX-License-Identifier: GPL-3.0-or-later
-- Spike #226. Lays a simulated cobble road (3 wide, ROAD_LEN long, heading +x) at each
-- site, then builds a village near the road end through the public settlements.*
-- steps, exactly as mcl_villages' build_a_settlement does, and reports:
--   whether the plan succeeded, how long each step took, how far the buildings reach,
--   whether any road node changed, and whether Living Villages published a record.
-- Every line of evidence starts with VST_.
local core = minetest
local S = settlements
local setting = function(k, d) return core.settings:get(k) or d end
local OFFSET = tonumber(setting('vst_offset', '24'))      -- road end -> planned centre, along the heading
local SITES = tonumber(setting('vst_sites', '1'))
local SPACING = tonumber(setting('vst_spacing', '600'))
local ROAD_LEN = 100
local HALF = 40                                             -- half_map_chunk_size, as mcl_villages:tool
local REACH = 160                                           -- emerge radius around the centre
local Y0, Y1 = tonumber(setting('vst_ymin', '-64')), tonumber(setting('vst_ymax', '127'))
local ROAD_NODE = setting('vst_road_node', 'mcl_core:cobble')
-- settlements: settlements.terraform, as build_a_settlement does.
-- protected: drop buildings within FOOT_MARGIN of the road, emerge the Living Villages
-- volume, then living_villages.terrain.terraform with the road as protected rectangles.
local MODE = setting('vst_terraform', 'settlements')
local FOOT_MARGIN = 3

local function say(tag, v) core.log('action', 'VST_' .. tag .. ' ' .. (type(v) == 'table' and core.serialize(v):gsub('^return ', '') or tostring(v))) end
local function ms(t) return math.floor((core.get_us_time() - t) / 1000) end

local function ground_y(x, z)
	for y = Y1, Y0, -1 do
		local n = core.get_node({x = x, y = y, z = z}).name
		local d = core.registered_nodes[n]
		if n ~= 'air' and n ~= 'ignore' and d and d.walkable and not n:find('leaves') and not n:find('tree') then
			return y, n
		end
	end
end

-- Road node facts as Living Villages sees them.
do
	local test = living_villages.terrain and living_villages.terrain.structure_test and living_villages.terrain.structure_test(core)
	local facts = {}
	for _, n in ipairs({'mcl_core:cobble', 'mcl_stairs:slab_cobble', 'mcl_stairs:stair_cobble', 'mcl_core:mossycobble',
			'mcl_core:stonebrick', 'mcl_core:stonebrickmossy', 'mcl_core:redsandstonesmooth2', 'mcl_mud:mud_bricks',
			'mcl_core:andesite_smooth', 'mcl_core:granite_smooth', 'mcl_core:grass_path'}) do
		local d = core.registered_nodes[n]
		facts[n] = {ground_content = d and d.is_ground_content ~= false, lv_structure = test and test(n) or 'n/a'}
	end
	core.after(0, function() say('ROAD_NODES', facts) end)
end

local results = {}

local function check_site(site)
	local changed, sample = 0, nil
	for _, c in ipairs(site.road) do
		for dy = 0, 3 do
			local p = {x = c.x, y = c.y + dy, z = c.z}
			local want = dy == 0 and ROAD_NODE or 'air'
			local got = core.get_node(p).name
			if got ~= want then
				changed = changed + 1
				sample = sample or (core.pos_to_string(p) .. ' ' .. want .. '->' .. got)
			end
		end
	end
	local rec = site.id and living_villages.villages.get(site.id)
	local near = living_villages.villages.nearby({x = site.centre.x, y = 0, z = site.centre.z}, 200, 10)
	local ids = {}
	for _, r in ipairs(near and near.records or {}) do ids[#ids + 1] = r.id end
	local out = {site = site.n, road_nodes_changed = changed, first_change = sample, expected_id = site.id,
		record = rec and {id = rec.id, bell = rec.bell, buildings = #rec.buildings, revision = rec.revision} or false,
		nearby_ids = ids}
	say('CHECK', out)
	return out
end

local function after_terraform(site, plan, pr, t_terraform, extra)
	local t = core.get_us_time()
	S.paths(plan)
	S.place_schematics(plan, pr)
	local out = {site = site.n, mode = MODE, terraform_ms = t_terraform, place_call_ms = ms(t), buildings = #plan}
	for k, v in pairs(extra or {}) do out[k] = v end
	say('BUILT', out)
	core.after(5, function() check_site(site) end)
	core.after(40, function() results[site.n] = check_site(site) end)
end

local function road_runs(site)
	local by, runs = {}, {}
	for _, c in ipairs(site.road) do
		local r = by[c.z]
		if r then r.x0, r.x1 = math.min(r.x0, c.x), math.max(r.x1, c.x) else by[c.z] = {x0 = c.x, x1 = c.x} end
	end
	for z, r in pairs(by) do runs[#runs + 1] = {x0 = r.x0, z0 = z, x1 = r.x1, z1 = z, margin = 1} end
	table.sort(runs, function(a, b) return a.z0 < b.z0 end)
	return runs
end

local function touches_road(site, b, by, margin)
	local s = by[b.name]
	local rot = b.rotat == '90' or b.rotat == '270'
	local w, d = rot and s.hdepth or s.hwidth, rot and s.hwidth or s.hdepth
	for _, c in ipairs(site.road) do
		if c.x >= b.pos.x - margin and c.x <= b.pos.x + w - 1 + margin and c.z >= b.pos.z - margin and c.z <= b.pos.z + d - 1 + margin then
			return true
		end
	end
	return false
end

local function build(site, plan, pr)
	if MODE ~= 'protected' then
		local t = core.get_us_time()
		S.terraform(plan, pr)
		return after_terraform(site, plan, pr, ms(t))
	end
	local by = {}
	for _, s in ipairs(S.schematic_table) do by[s.name] = s end
	local kept, dropped = {}, 0
	for _, b in ipairs(plan) do
		if touches_road(site, b, by, FOOT_MARGIN) then
			if b.name == 'belltower' then say('FILTER', {site = site.n, belltower_on_road = true}); return end
			dropped = dropped + 1
		else
			kept[#kept + 1] = b
		end
	end
	local runs = road_runs(site)
	local vol, why = living_villages.terrain.volume(kept, S.schematic_table, {protected = runs})
	if not vol then say('VOLUME', {site = site.n, error = tostring(why)}); return end
	local t0 = core.get_us_time()
	core.emerge_area(vol.minp, vol.maxp, function(_, _, left)
		if left > 0 then return end
		core.after(0, function()
			local volume_emerge_ms = ms(t0)
			local t = core.get_us_time()
			local ok, stats = living_villages.terrain.terraform(kept, pr, {schematic_table = S.schematic_table, protected = runs})
			local t_terraform = ms(t)
			if not ok then say('TERRAFORM', {site = site.n, ok = false, why = tostring(stats)}); return end
			after_terraform(site, kept, pr, t_terraform, {dropped_near_road = dropped, volume = vol,
				volume_emerge_ms = volume_emerge_ms, unloaded_blocks = stats.unloaded_blocks, changed = stats.changed})
		end)
	end)
end

local function footprint_stats(site, plan)
	local by = {}
	for _, s in ipairs(S.schematic_table) do by[s.name] = s end
	local hall = plan[1].pos
	local reach, min_road = 0, math.huge
	for _, b in ipairs(plan) do
		local s = by[b.name]
		local rot = b.rotat == '90' or b.rotat == '270'
		local w, d = rot and s.hdepth or s.hwidth, rot and s.hwidth or s.hdepth
		local x0, z0, x1, z1 = b.pos.x, b.pos.z, b.pos.x + w - 1, b.pos.z + d - 1
		for _, cx in ipairs({x0, x1}) do for _, cz in ipairs({z0, z1}) do
			reach = math.max(reach, math.sqrt((cx - site.centre.x) ^ 2 + (cz - site.centre.z) ^ 2))
		end end
		for _, c in ipairs(site.road) do
			local dx = math.max(x0 - c.x, 0, c.x - x1)
			local dz = math.max(z0 - c.z, 0, c.z - z1)
			min_road = math.min(min_road, math.sqrt(dx * dx + dz * dz))
		end
	end
	return {hall = hall, hall_offset_from_centre = math.floor(math.sqrt((hall.x - site.centre.x) ^ 2 + (hall.z - site.centre.z) ^ 2)),
		reach_from_centre = math.floor(reach), min_gap_building_to_road = min_road}
end

local function run_site(n, done)
	local ex, ez = (n - 1) * SPACING, 0
	local site = {n = n, road = {}}
	local minp = {x = ex - ROAD_LEN - 16, y = Y0, z = ez - REACH}
	local maxp = {x = ex + OFFSET + REACH, y = Y1, z = ez + REACH}
	local t = core.get_us_time()
	core.emerge_area(minp, maxp, function(_, _, left)
		if left > 0 then return end
		core.after(1, function()
			local emerge_ms = ms(t)
			-- Simulated road: a cobble top following the ground, clear above.
			for x = ex - ROAD_LEN + 1, ex do
				for z = ez - 1, ez + 1 do
					local y = ground_y(x, z)
					if y then
						core.set_node({x = x, y = y, z = z}, {name = ROAD_NODE})
						for dy = 1, 3 do core.set_node({x = x, y = y + dy, z = z}, {name = 'air'}) end
						site.road[#site.road + 1] = {x = x, y = y, z = z}
					end
				end
			end
			local cy, cname = ground_y(ex + OFFSET, ez)
			site.centre = {x = ex + OFFSET, y = cy or 0, z = ez}
			local end_y = ground_y(ex, ez)
			say('SITE', {site = n, road_end = {x = ex, y = end_y, z = ez}, centre = site.centre, centre_ground = cname,
				road_cells = #site.road, emerge_ms = emerge_ms})
			local tapi = rawget(_G, 'towns_api')
			if tapi then
				local ex = tapi.exclusions({x1 = site.centre.x - 200, z1 = site.centre.z - 200, x2 = site.centre.x + 200, z2 = site.centre.z + 200})
				local kinds = {}
				for _, item in ipairs(ex or {}) do kinds[#kinds + 1] = item.kind .. ':' .. tostring(item.state) end
				say('TOWNS', {site = n, writer = tapi.writer() or false, exclusions = kinds})
			end
			local pr = PseudoRandom(1000 + n)
			local pmin = {x = site.centre.x - HALF, y = site.centre.y - HALF, z = site.centre.z - HALF}
			local pmax = {x = site.centre.x + HALF, y = site.centre.y + HALF, z = site.centre.z + HALF}
			local t2 = core.get_us_time()
			local ok, plan = pcall(S.create_site_plan, pmax, pmin, pr)
			local plan_ms = ms(t2)
			if not ok then say('PLAN', {site = n, error = tostring(plan)}); results[n] = {site = n, plan = 'error'}; return done() end
			if not plan then
				say('PLAN', {site = n, ok = false, plan_ms = plan_ms})
				results[n] = {site = n, plan = false}
				return done()
			end
			for _, b in ipairs(plan) do
				if b.name == 'belltower' then site.id = ('v1:%d,%d,%d'):format(b.pos.x, b.pos.y, b.pos.z) end
			end
			local stats = footprint_stats(site, plan)
			stats.site, stats.ok, stats.buildings, stats.plan_ms, stats.expected_id = n, true, #plan, plan_ms, site.id
			say('PLAN', stats)
			build(site, plan, pr)
			core.after(45, done)
		end)
	end)
end

core.after(3, function()
	say('START', {mode = MODE, road_node = ROAD_NODE, offset = OFFSET, sites = SITES, towns_guard = rawget(_G, 'towns') and towns.auto_village_guard ~= nil or false,
		mg = core.get_mapgen_setting('mg_name')})
	local n = 0
	local function next_site()
		n = n + 1
		if n > SITES then
			local built, planned, intact, published = 0, 0, 0, 0
			for i = 1, SITES do
				local r = results[i]
				if r and r.road_nodes_changed then
					planned, built = planned + 1, built + 1
					if r.road_nodes_changed == 0 then intact = intact + 1 end
					if r.record then published = published + 1 end
				end
			end
			say('SUMMARY', {sites = SITES, planned_and_built = built, road_intact = intact, published = published})
			if built > 0 and intact == built and published == built then say('PASS', 'all built villages published, roads intact') end
			core.request_shutdown('village spawn trial complete', false, 0)
			return
		end
		run_site(n, next_site)
	end
	next_site()
end)
