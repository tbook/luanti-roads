-- Roadside buildings placed beside new roads (#170, #193). Hand-written in the
-- Towns workshop shape plus `class` and `weight`. Paths are relative to the
-- roads mod. The canonical front faces -Z and row 0 is the ground row.
-- Attribution: schematics/roadside/NOTICE.md.
return {
	hut = {
		id = "hut", label = "Hut", class = "hut", weight = 3,
		path = "schematics/roadside/small_house.mts",
		data_path = "schematics/roadside/small_house.lua",
		size = {x = 9, y = 9, z = 8}, ground_offset = 0,
		entrance = {x = 4, y = 2, z = 2, facing = "-Z"},
		entrance_kind = "door",
	},
	farm = {
		id = "farm", label = "Farm", class = "farm", weight = 1,
		path = "schematics/roadside/farm.mts",
		data_path = "schematics/roadside/farm.lua",
		size = {x = 17, y = 2, z = 13}, ground_offset = 0,
		entrance_kind = "object",
	},
}
