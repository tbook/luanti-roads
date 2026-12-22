-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside building placement (#194). Derived from Towns (same author, GPL-3.0):
-- src/schematic.lua, trimmed to what a roadside building needs. Towns' preflight,
-- region model, door check and resident enumeration are left out.
-- Pure: every engine call comes in through `engine`, so this runs under plain Lua 5.1.
--
-- engine fields used: read_schematic(path) -> {size, data}, load_sidecar(path) -> table,
-- place_schematic(pos, path, rotation, nil, true), get_node(pos), swap_node(pos, node),
-- get_meta(pos), get_item_group(name, group), registered_nodes[name].on_construct.
local M = {}

-- Nodes whose on_construct the placer calls (Towns' node_setup support list, trimmed).
local ON_CONSTRUCT = {
 ["mcl_jukebox:jukebox"] = true,
 ["mcl_barrels:barrel_closed"] = true,
 ["mcl_furnaces:furnace"] = true,
 ["mcl_smoker:smoker"] = true,
 ["mcl_blast_furnace:blast_furnace"] = true,
 ["mcl_composters:composter"] = true,
 ["mcl_grindstone:grindstone"] = true,
 ["mcl_smithing_table:table"] = true,
 ["mcl_itemframes:plate"] = true,
 ["mcl_fences:fence_gate"] = true,
 ["mcl_crimson:warped_fence_gate"] = true,
 ["mcl_fences:dark_oak_fence_gate"] = true,
 ["mcl_fences:acacia_fence_gate"] = true,
}

-- Chests get their inventory lists ensured only (no on_construct: it merges adjacent
-- chests and swaps variants, which would corrupt the authored layout). Towns' node_setup.
local CHEST_LISTS = {main = 27, input = 1}
local CHESTS = {
 ["mcl_chests:chest_small"] = true,
 ["mcl_chests:chest_left"] = true,
 ["mcl_chests:chest_right"] = true,
 ["mcl_chests:trapped_chest_small"] = true,
 ["mcl_chests:trapped_chest_left"] = true,
 ["mcl_chests:trapped_chest_right"] = true,
}

-- Schematic offset -> world offset relative to the min corner, for rotation 0/90/180/270.
function M.rotate_offset(size, p, rotation)
 local x, z = p.x, p.z
 rotation = tonumber(rotation)
 assert(rotation == 0 or rotation == 90 or rotation == 180 or rotation == 270, 'invalid schematic rotation')
 if rotation == 90 then x, z = z, size.x - 1 - x
 elseif rotation == 180 then x, z = size.x - 1 - x, size.z - 1 - z
 elseif rotation == 270 then x, z = size.z - 1 - z, x end
 return {x = x, y = p.y, z = z}
end

-- VoxeLibre walls keep their connections in the node NAME ("<base>_N"). Recompute N
-- from the placed neighbours, as the game's update_wall does. `at(dx, dy, dz)` returns
-- the node name at that offset from the wall, or nil outside the structure.
local WALL_DIRS = {{1, 0, 1}, {0, 1, 2}, {-1, 0, 4}, {0, -1, 8}}
function M.wall_name(name, at, item_group)
 local base = name:match('^(.*_)%d+$')
 if not base then return name end
 local function connects(n)
  return n ~= nil and (item_group(n, 'wall') == 1 or item_group(n, 'solid') == 1)
 end
 local sum = 0
 for _, d in ipairs(WALL_DIRS) do
  if connects(at(d[1], 0, d[2])) then sum = sum + d[3] end
 end
 if sum == 5 or sum == 10 then
  local above = at(0, 1, 0)
  if connects(above) or (above ~= nil and item_group(above, 'torch') == 1) then sum = sum + 11 end
 end
 return base .. sum
end

-- VoxeLibre armchairs keep their facing in the node NAME ("armchair_<N>_<color>"), so
-- turning the building by `quarter_turns` advances the variant by the same amount.
function M.turn_armchair(name, quarter_turns)
 local n, color = name:match('^mcl_decor:armchair_([123])_(.+)$')
 if not n then
  color = name:match('^mcl_decor:armchair_(.+)$')
  n = 0
 end
 if not color then return name end
 n = (tonumber(n) + quarter_turns) % 4
 if n == 0 then return 'mcl_decor:armchair_' .. color end
 return 'mcl_decor:armchair_' .. n .. '_' .. color
end

local function offset_pos(pos, o)
 return {x = pos.x + o.x, y = pos.y + o.y, z = pos.z + o.z}
end

-- Places `entry` (a catalog entry; paths relative to modpath) with its min corner at
-- `pos`. pos.y is the ground row: schematic row 0 lands there. Returns
-- true, {box = {min, max}, beds = {bed bottom positions}} or nil, reason.
function M.place(entry, pos, rotation, modpath, engine)
 rotation = tonumber(rotation)
 assert(rotation == 0 or rotation == 90 or rotation == 180 or rotation == 270, 'invalid schematic rotation')
 local path = modpath .. '/' .. entry.path
 local s = engine.read_schematic(path)
 if type(s) ~= 'table' then return nil, 'unreadable schematic' end
 local saved = {}
 if entry.data_path then
  local sidecar = engine.load_sidecar(modpath .. '/' .. entry.data_path)
  if type(sidecar) ~= 'table' then return nil, 'unreadable sidecar' end
  saved = sidecar.metadata or {}
 end
 if not engine.place_schematic(pos, path, tostring(rotation), nil, true) then
  return nil, 'schematic placement failed'
 end

 local turns = rotation / 90
 local sx, sy, sz = s.size.x, s.size.y, s.size.z
 if turns % 2 == 1 then sx, sz = sz, sx end
 -- Neighbours count only inside the placed structure.
 local function inside(p)
  return p.x >= pos.x and p.x < pos.x + sx and p.y >= pos.y and p.y < pos.y + sy
   and p.z >= pos.z and p.z < pos.z + sz
 end
 local function item_group(name, group) return engine.get_item_group(name, group) end

 local beds = {}
 for z = 0, s.size.z - 1 do for y = 0, s.size.y - 1 do for x = 0, s.size.x - 1 do
  local p = offset_pos(pos, M.rotate_offset(s.size, {x = x, y = y, z = z}, rotation))
  local node = engine.get_node(p)
  if node.name:find('^mcl_decor:armchair_') then
   local src = s.data[z * s.size.y * s.size.x + y * s.size.x + x + 1]
   engine.swap_node(p, {name = M.turn_armchair(src.name, turns), param2 = ((src.param2 or 0) + turns) % 4})
   node = engine.get_node(p)
  end
  if node.name ~= 'air' then
   if item_group(node.name, 'wall') > 0 then
    local name = M.wall_name(node.name, function(dx, dy, dz)
     local q = {x = p.x + dx, y = p.y + dy, z = p.z + dz}
     if not inside(q) then return nil end
     local n = engine.get_node(q).name
     return n ~= 'air' and n or nil
    end, item_group)
    if name ~= node.name then
     engine.swap_node(p, {name = name, param2 = node.param2})
     node = engine.get_node(p)
    end
   end
   if node.name:find('^mcl_beds:bed_.+_bottom$') then beds[#beds + 1] = p end
   if CHESTS[node.name] then
    local inv = engine.get_meta(p):get_inventory()
    for list, size in pairs(CHEST_LISTS) do
     if inv:get_size(list) == 0 then inv:set_size(list, size) end
    end
    -- The visible chest is an entity that place_schematic does not spawn. Skip the right
    -- half of a double chest, which has no chest_entity group.
    if engine.refresh_chest and engine.get_item_group(node.name, 'chest_entity') > 0 then
     engine.refresh_chest(p, node)
    end
   end
   local def = engine.registered_nodes[node.name]
   if ON_CONSTRUCT[node.name] and def and def.on_construct then def.on_construct(p) end
  end
 end end end

 -- Saved metadata and inventories, after on_construct as in Towns.
 for _, entry_meta in ipairs(saved) do
  local p = offset_pos(pos, M.rotate_offset(s.size, entry_meta.offset, rotation))
  local meta = engine.get_meta(p)
  for key, value in pairs(entry_meta.fields or {}) do meta:set_string(key, value) end
  local inv = meta:get_inventory()
  for name, items in pairs(entry_meta.inventory or {}) do
   inv:set_size(name, #items)
   inv:set_list(name, items)
  end
 end

 local box = {
  min = {x = pos.x, y = pos.y, z = pos.z},
  max = {x = pos.x + sx - 1, y = pos.y + sy - 1, z = pos.z + sz - 1},
 }
 return true, {box = box, beds = beds}
end

return M
