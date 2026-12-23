-- SPDX-License-Identifier: GPL-3.0-or-later
-- Engine glue for the decorative working masons (#126). src/mason.lua decides which
-- roads get a mason; this module spawns, moves and removes the country_roads:mason entity and
-- plays its idle work effect. Masons are never saved (static_save = false), never
-- interactive, and are rebuilt from growth road state each session. The growth store
-- is read only. Nothing here changes growth planning, building or records.
local entity = {}

local ENTITY = "country_roads:mason"
local PASS_INTERVAL = 2           -- seconds between plan passes
local LOG_INTERVAL = 60           -- seconds between logged pass errors
local TAP_IDLE, TAP_BUSY = 4, 0.8 -- seconds between work effects (idle, planning/building)
local TEXTURE = "default_cobble.png"
local SOUND = "default_dig_cracky"

local function puff(core, pos, amount)
    core.add_particlespawner({amount = amount, time = 0.3,
        minpos = {x = pos.x - 0.25, y = pos.y + 0.2, z = pos.z - 0.25},
        maxpos = {x = pos.x + 0.25, y = pos.y + 0.6, z = pos.z + 0.25},
        minvel = {x = -0.3, y = 0.3, z = -0.3}, maxvel = {x = 0.3, y = 0.8, z = 0.3},
        minacc = {x = 0, y = -1, z = 0}, maxacc = {x = 0, y = -1, z = 0},
        minexptime = 0.4, maxexptime = 0.8, minsize = 0.4, maxsize = 0.9,
        collisiondetection = false, texture = TEXTURE})
end

local function register(core)
    core.register_entity(ENTITY, {
        initial_properties = {
            visual = "mesh",
            mesh = "mobs_mc_villager.b3d",
            textures = {"mobs_mc_villager_mason.png", "mobs_mc_villager_mason.png"},
            physical = false,
            pointable = false,
            immortal = true,
            makes_footstep_sound = false,
        },
        static_save = false,
        busy = false,
        on_activate = function(self)
            -- Stand frame of the villager model.
            self.object:set_animation({x = 0, y = 0}, 0, 0, false)
        end,
        on_punch = function() return true end,
        on_step = function(self, dtime)
            self.timer = (self.timer or 0) + dtime
            local interval = self.busy and TAP_BUSY or TAP_IDLE
            if self.timer < interval then return end
            self.timer = 0
            local pos = self.object:get_pos()
            if not pos then return end
            puff(core, pos, self.busy and 4 or 2)
            core.sound_play(SOUND, {pos = pos, gain = 0.15, max_hear_distance = 12})
        end,
    })
end

-- Installs the mason service. deps: mason (pure src/mason.lua), surface (player_feet),
-- growth (store with road_ids/road). Returns true, or false and a reason when the
-- mason look is unavailable (mobs_mc supplies the villager mesh).
function entity.install(core, deps)
    if not core.get_modpath("mobs_mc") then
        return false, "mobs_mc (villager model) is not installed"
    end
    register(core)
    local mason, surface, growth = deps.mason, deps.surface, deps.growth
    local live = {}   -- road_id -> {object, pos, revision, facing}
    local acc = 0

    local function roads()
        local list = {}
        for _, id in ipairs(growth:road_ids()) do
            local road = growth:road(id)
            if road then
                list[#list + 1] = {road_id = id, state = road.state, endpoint = road.endpoint,
                    preferred = road.preferred, revision = road.revision}
            end
        end
        return list
    end

    local function players()
        local list = {}
        for _, player in ipairs(core.get_connected_players()) do
            if player:get_hp() > 0 then
                local feet = surface.player_feet(player)
                if feet then list[#list + 1] = feet end
            end
        end
        return list
    end

    local function pass()
        -- Objects removed by unloading or by the engine are forgotten, not repaired.
        local current = {}
        for id, s in pairs(live) do
            if s.object:get_pos() then
                current[id] = {pos = s.pos, revision = s.revision, facing = s.facing}
            else
                live[id] = nil
            end
        end
        local plan = mason.plan(roads(), players(), current)
        for _, id in ipairs(plan.remove) do
            local s = live[id]
            if s then
                local pos = s.object:get_pos()
                if pos then
                    puff(core, pos, 3)
                    s.object:remove()
                end
                live[id] = nil
            end
        end
        local spawn, move = {}, {}
        for _, id in ipairs(plan.spawn) do spawn[id] = true end
        for _, id in ipairs(plan.move) do move[id] = true end
        for _, entry in ipairs(plan.desired) do
            local id, s = entry.road_id, live[entry.road_id]
            -- The endpoint is the surface node; its top is half a node above it.
            local loaded = core.get_node_or_nil({x = entry.pos.x, y = entry.pos.y - 0.5, z = entry.pos.z}) ~= nil
            local yaw = core.dir_to_yaw({x = entry.facing.x, y = 0, z = entry.facing.z})
            if spawn[id] and loaded then
                local obj = core.add_entity(entry.pos, ENTITY)
                if obj then
                    s = {object = obj, pos = entry.pos, revision = entry.revision, facing = entry.facing}
                    live[id] = s
                    obj:set_yaw(yaw)
                end
            elseif move[id] and loaded and s then
                s.object:set_pos(entry.pos)
                s.object:set_yaw(yaw)
                s.pos, s.revision, s.facing = entry.pos, entry.revision, entry.facing
            end
            if s then
                local ent = s.object:get_luaentity()
                if ent then ent.busy = entry.busy end
            end
        end
    end

    -- Decorative only: a failing pass must never take the server down. Errors are logged
    -- at most once per LOG_INTERVAL seconds.
    local last_error_log = -math.huge
    core.register_globalstep(function(dtime)
        acc = acc + dtime
        if acc < PASS_INTERVAL then return end
        acc = 0
        local ok, err = pcall(pass)
        if not ok then
            local t = core.get_us_time() / 1000000
            if t - last_error_log >= LOG_INTERVAL then
                last_error_log = t
                core.log("error", "[roads] working masons pass failed: " .. tostring(err))
            end
        end
    end)
    return true
end

return entity
