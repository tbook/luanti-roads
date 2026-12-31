-- SPDX-License-Identifier: GPL-3.0-or-later
local modname=core.get_current_modname()
local modpath=core.get_modpath(modname)
local function load(path) return dofile(modpath.."/"..path) end

local road_materials=load("src/road_materials.lua")
local raster=load("src/raster.lua")
local edges=load("src/edges.lua")
local planner=load("src/planner.lua")
local plans=load("src/plans.lua")
local survey=load("src/survey.lua")
local surface=load("src/surface.lua")
local connectors=load("src/connectors.lua")
local survey_job=load("src/survey_job.lua")
local voxelibre=load("src/voxelibre.lua")
local lifecycle=load("src/jobs.lua")
local commands=load("src/commands.lua")
local preview=load("src/preview.lua")
local build=load("src/build.lua")
local seam=load("src/seam.lua")
local towns_adapter=load("src/towns_adapter.lua")
local towns_destinations=load("src/towns_destinations.lua")
local road_destinations=load("src/road_destinations.lua")
local village_adapter=load("src/village_adapter.lua")
local village_destinations=load("src/village_destinations.lua")
local natural_ground=load("src/natural_ground.lua")
local village_departures=load("src/village_departures.lua")
local village_departures_auto=load("src/village_departures_auto.lua")
local outward_store=load("src/outward_store.lua")
local outward=load("src/outward.lua")
local growth_store=load("src/growth_store.lua")
local growth=load("src/growth.lua")
local growth_scheduler=load("src/growth_scheduler.lua")
local growth_registration=load("src/growth_registration.lua")
local growth_policy=load("src/growth_policy.lua")
local outward_policy=load("src/outward_policy.lua")
local outward_auto=load("src/outward_auto.lua")
local outward_cardinal=load("src/outward_cardinal.lua")
local road_shapes=load("src/road_shapes.lua")
local dock_geometry=load("src/dock_geometry.lua")
local dock_candidates=load("src/dock_candidates.lua")
local bridge_geometry=load("src/bridge_geometry.lua")
local bridge_candidates=load("src/bridge_candidates.lua")
local track=load("src/track.lua")
local local_path=load("src/local_path.lua")
local mason=load("src/mason.lua")
local mason_entity=load("src/mason_entity.lua")

assert(edges.set_raster(raster))
assert(planner.set_edges(edges))
assert(plans.set_dependencies(raster,edges))
assert(track.set_dependencies(raster,edges))
assert(local_path.set_dependencies(raster,edges))
seam.set_canonical_name(surface.canonical)
planner.set_seam_dependencies(seam,raster)
plans.set_seam_dependency(seam)
seam.set_classify(surface.classify)
plans.set_shapes_dependency(road_shapes)
build.set_seam_dependencies(seam,raster)
build.set_dock_dependency(dock_geometry)
build.set_bridge_dependency(bridge_geometry)

local function world_config()
    local vars=rawget(_G,"mcl_vars")
    local world,err=voxelibre.world_config(core,vars,survey.ENGINE_COORD_LIMIT)
    if not world then return nil,err end
    return {world=world,
        planner={weights={slope=4,turn=2,cut=1,fill=1},road_material=road_materials.default.full},
        composition={road_material=road_materials.default.full,shapes=true},
    }
end

-- Biome name at a position, or nil when the engine has no answer.
local function biome_at(x,y,z)
    local data=core.get_biome_data and core.get_biome_data({x=x,y=y,z=z})
    return data and core.get_biome_name(data.biome) or nil
end
local function round(n) return math.floor(n+0.5) end
local function now() return core.get_us_time()/1000000 end
local access=surface.engine_access(core)
local ops={now=now,after=function(delay,fn) core.after(delay,fn) end,
    start_survey=function(first,second,owner,config)
        if type(config)~="table" then return nil,{code="unsupported_world",reason="world configuration is missing"} end
        local a={x=round(first.x),y=round(first.y),z=round(first.z)}
        local b={x=round(second.x),y=round(second.y),z=round(second.z)}
        return survey_job.new(survey,surface,{
            now=now,after=function(delay,fn) core.after(delay,fn) end,
            emerge=function(minp,maxp,callback) core.emerge_area(minp,maxp,callback) end,
            load_area=function(minp,maxp) return core.load_area(minp,maxp) end,
            access=access,actions={cancelled=core.EMERGE_CANCELLED,errored=core.EMERGE_ERRORED,
                memory=core.EMERGE_FROM_MEMORY,disk=core.EMERGE_FROM_DISK,generated=core.EMERGE_GENERATED},
        },a,b,owner,config)
    end,
    resolve_endpoints=function(terrain,first,second)
        return connectors.endpoints(terrain,first,second,access,
            function(minp,maxp) return core.load_area(minp,maxp) end,surface,edges)
    end,
    new_planner=function(terrain,request,config)
        local planner_config={weights=config.weights,road_material=config.road_material,
            max_expansions=config.max_expansions,seam_access=config.seam_access,
            seam_has_timer=config.seam_has_timer,dock_geometry=dock_geometry,dock_classify=surface.classify}
        return planner.new(terrain,request,planner_config)
    end,
    compose=function(terrain,route,config)
        local options={}
        for k,v in pairs(config) do options[k]=v end
        options.dock_geometry=dock_geometry; options.dock_classify=surface.classify
        options.biome_at=biome_at
        if options.marker_node==nil and core.registered_nodes['mcl_walls:diorite_0'] then options.marker_node='mcl_walls:diorite_0' end
        options.bridge_geometry=bridge_geometry; options.bridge_classify=surface.classify
        return plans.compose(terrain,route,options)
    end,
    start_build=function(plan,done,guard)
        return build.new(plan,{now=now,guard=guard,after=function(delay,fn) core.after(delay,fn) end,
            load=function(minp,maxp) return core.load_area(minp,maxp) end,
            access=access,classify=surface.classify,trunks=surface.trunk_nodes,
            has_timer=function(pos) return core.get_node_timer(pos):is_started() end,
            write=function(pos,node) core.swap_node(pos,node) end},done)
    end,
}
-- Published-exit endpoint resolution for the outward-road service.
ops.exit_endpoints=function(terrain,descriptor,target)
    return connectors.exit_endpoints(terrain,descriptor,target,access,
        function(minp,maxp) return core.load_area(minp,maxp) end,surface,edges)
end
-- Roadside buildings (#170, #193) use Living Villages' terrain API. Living Villages is a hard
-- dependency, but its API may still be missing in a broken install. Nothing reads this flag yet.
local roadside_enabled=true
do
    local lv=rawget(_G,"living_villages")
    local terrain=type(lv)=="table" and lv.terrain or nil
    if type(terrain)~="table" or type(terrain.volume)~="function" or type(terrain.terraform)~="function" then
        roadside_enabled=false
        core.log("warning","[roads] roadside buildings are disabled: living_villages terrain API is missing")
    end
end
local controller,err=lifecycle.new()
if not controller then error("[roads] cannot initialize job slot: "..tostring(err.reason)) end
local preview_renderer,preview_error=preview.new(core,function() return core.get_us_time()/1000000 end)
if not preview_renderer then error("[roads] cannot initialize route preview: "..tostring(preview_error.reason)) end
-- Outward-road service. Towns is optional: without towns_api the service
-- reports towns_unavailable and village departures are unaffected. The
-- /roads_outward command is registered after the service exists.
local outward_deps=nil
local growth_deps=nil
local village_deps=nil
do
    local mod_storage=core.get_mod_storage()
    local towns=towns_adapter.new(function() return rawget(_G,"towns_api") end,now)
    local store=outward_store.new({
        storage={get=function(key) local v=mod_storage:get_string(key); if v=="" then return nil end return v end,
            set=function(key,value) mod_storage:set_string(key,value) end,
            keys=function() return mod_storage:get_keys() end},
        serialize=core.serialize,
        deserialize=function(text) return core.deserialize(text,true) end,
        now=os.time})
    -- Growth lifecycle. /roads_grow drives it. Automatic growth (player proximity,
    -- src/growth_scheduler.lua) is on unless the roads_growth_automatic setting is false. Completed
    -- Towns settlements are the only destination provider: the provider is absent
    -- (cycles scan nothing and grow directionally) unless towns_api is installed,
    -- and an installed but unhealthy Towns fails a cycle closed. The outward
    -- service records growth seeds and consults incoming claims.
    local growth_storage={get=function(key) local v=mod_storage:get_string(key); if v=="" then return nil end return v end,
        set=function(key,value) mod_storage:set_string(key,value) end}
    local growth_db=growth_store.new({storage=growth_storage,serialize=core.serialize,
        deserialize=function(text) return core.deserialize(text,true) end,now=os.time})
    local outward_service
    local town_destinations=towns_destinations.new({towns=towns,outward=function() return outward_service end,
        connectors=connectors,edges=edges,raster=raster,surface=surface,access=access,
        load=function(minp,maxp) return core.load_area(minp,maxp) end,
        has_timer=function(pos) return core.get_node_timer(pos):is_started() end,owner=growth.OWNER,
        present=function() return type(rawget(_G,"towns_api"))=="table" end})
    -- Existing registered roads are the second destination provider: T junctions and
    -- end-to-end joins. It reads only the growth registry, never the world's mapblocks.
    local road_joins=road_destinations.new({store=growth_db,digest=towns_destinations.revision,connectors=connectors,
        edges=edges,raster=raster,surface=surface,access=access,
        load=function(minp,maxp) return core.load_area(minp,maxp) end,
        has_timer=function(pos) return core.get_node_timer(pos):is_started() end,owner=growth.OWNER})
    local villages=village_adapter.new(function() return rawget(_G,"living_villages") end)
    -- Village departures (#113): up to two roads leave a completed village and an incoming road
    -- counts as one of them. With roads_village_departures=false nothing departs and arrivals are
    -- not capped. The slot lookup is wired below, once the departure service exists.
    local village_departures_enabled=core.settings:get_bool("roads_village_departures",true)==true
    local village_slots
    local village_arrivals=village_destinations.new({villages=villages,access=access,surface=surface,owner=growth.OWNER,
        ground=natural_ground,
        slots=village_departures_enabled and function(id) if village_slots then return village_slots(id) end return nil end or nil,
        max_roads=village_departures.MAX_ROADS,
        load=function(minp,maxp) return core.load_area(minp,maxp) end,
        present=function() local lv=rawget(_G,"living_villages"); return type(lv)=="table" and lv.villages~=nil end})
    local growth_providers=setmetatable({},{__index=function(_,kind)
        if kind=="road" then return road_joins.providers.road end
        if kind=="village" then return village_arrivals.providers.village end
        return town_destinations.providers[kind]
    end})
    local roadside_hook=nil -- set below once the roadside service exists (#197)
    local road_end_hook=nil -- set below once the village spawn service exists (#228)
    local growth_service,growth_error=growth.new({policy=growth_policy,
        on_segment_built=function(road_id,segment_id) if roadside_hook then roadside_hook(road_id,segment_id) end end,
        on_road_ended=function(road_id,info) if road_end_hook then road_end_hook(road_id,info) end end,store=growth_db,jobs=controller,now=now,after=ops.after,
        providers=growth_providers,
        attachments={town=town_destinations.attachments.town,road=road_joins.attachments.road,village=village_arrivals.attachments.village},
        destination_unavailable=function(d)
            if d.kind=="road" then return road_joins.unavailable(d) end
            if d.kind=="village" then return village_arrivals.unavailable(d) end
            return town_destinations.unavailable(d)
        end,
        raster=raster,seam=seam,access=access,has_timer=function(pos) return core.get_node_timer(pos):is_started() end,
        classify=surface.classify,load_area=function(minp,maxp) return core.load_area(minp,maxp) end,
        world_config=world_config,survey=survey,start_survey=ops.start_survey,new_planner=ops.new_planner,
        compose=ops.compose,start_build=ops.start_build,dock_candidates=dock_candidates,bridge_candidates=bridge_candidates,bridge_geometry=bridge_geometry,track=track,towns=towns,wrap_terrain=towns_adapter.wrap_terrain,
        save_interval=function() return tonumber(core.settings:get("server_map_save_interval")) or 5.3 end,
        find_operation=function(op_id) return outward_service and outward_service:operation(op_id) or nil end,
        log=function(level,message) core.log(level,message) end})
    if not growth_service then error("[roads] cannot initialize growth service: "..tostring(growth_error.reason)) end
    -- Proximity activation (#53). Disabled by default: with the setting off there is
    -- no globalstep and nothing calls extend automatically. Commands are unaffected.
    local automatic=core.settings:get_bool("roads_growth_automatic",true)==true
    local registration=growth_registration.new({enabled=automatic,now=now,store=growth_db,
        adopt=function(id,actor) return growth_service:adopt(id,actor) end})
    local proximity,proximity_error=growth_scheduler.new({enabled=automatic,now=now,
        connected=function()
            local names={}
            for _,player in ipairs(core.get_connected_players()) do names[#names+1]=player:get_player_name() end
            return names
        end,
        sample=function(name)
            local player=core.get_player_by_name(name)
            if not player or player:get_hp()<=0 then return nil end
            return surface.player_feet(player)
        end,
        roads=function()
            local list={}
            for _,id in ipairs(growth_db:road_ids()) do
                local road=growth_db:road(id)
                if road then
                    list[#list+1]={road_id=id,revision=road.revision,endpoint=road.endpoint,state=road.state,activation=road.activation,
                        retry_at=growth_service:wait_until(id,road.revision)}
                end
            end
            return list
        end,
        slot_busy=function() return controller.active~=nil end,
        extend=function(road_id,actor) return growth_service:extend(road_id,actor) end,
        log=function(level,message) core.log(level,message) end})
    if not proximity then error("[roads] cannot initialize growth proximity scheduler: "..tostring(proximity_error.reason)) end
    if automatic then
        core.register_globalstep(function(dtime) registration:step(); proximity:step() end)
        core.log("action","[roads] automatic growth is enabled (roads_growth_automatic)")
    end
    -- Working masons (#126): decorative only, derived from in-progress growth roads and
    -- never saved. Independent of roads_growth_automatic; read-only over growth state.
    if core.settings:get_bool("roads_mason_enabled",true)==true then
        local masons_ok,masons_reason=mason_entity.install(core,{mason=mason,surface=surface,growth=growth_db})
        if masons_ok then core.log("action","[roads] working masons are enabled (roads_mason_enabled)")
        else core.log("warning","[roads] working masons are disabled: "..tostring(masons_reason)) end
    end
    local outward_ops={jobs=controller,growth=growth_service.hooks,towns=towns,store=store,now=now,after=ops.after,
        world_config=world_config,survey=survey,start_survey=ops.start_survey,
        exit_endpoints=ops.exit_endpoints,new_planner=ops.new_planner,compose=ops.compose,
        start_build=ops.start_build,wrap_terrain=towns_adapter.wrap_terrain,
        save_interval=function() return tonumber(core.settings:get("server_map_save_interval")) or 5.3 end,
        log=function(level,message) core.log(level,message) end,
        notify=function(name,summary)
            if summary.active then return end
            local player=core.get_player_by_name(name)
            if player then
                core.chat_send_player(name,"[roads] outward road "..tostring(summary.op_id)..": "..tostring(summary.state)
                    ..(summary.error and (" ("..tostring(summary.error.code)..": "..tostring(summary.error.reason)..")") or ""))
            end
        end}
    local service,service_error=outward.new(outward_ops)
    if not service then error("[roads] cannot initialize outward service: "..tostring(service_error.reason)) end
    outward_service=service
    service:recover()
    growth_service:recover()
    rawset(_G,"country_roads",{outward=service,growth=growth_service,roadside_enabled=roadside_enabled})
    -- Roadside buildings (#170, #197): new plain road legs may get a building beside them.
    if roadside_enabled and core.settings:get_bool("roads_roadside_buildings",true)==true then
        local roadside_sites=load("src/roadside_sites.lua")
        local roadside_catalog=load("src/roadside_catalog.lua")
        local roadside_place=load("src/roadside_place.lua")
        local roadside_store=load("src/roadside_store.lua")
        local roadside_service=load("src/roadside_service.lua")
        local roadside_residents=load("src/roadside_residents.lua")
        -- Exported Towns workshop buildings (#213) live in their own folder; the hand-written catalog wins on a duplicate id.
        local catalog_entries=load("schematics/roadside/catalog.lua")
        local workshop_file=io.open(modpath.."/schematics/roadside/workshop/catalog.lua","rb")
        if workshop_file then
            workshop_file:close()
            catalog_entries=roadside_catalog.merge(catalog_entries,load("schematics/roadside/workshop/catalog.lua"),function(message) core.log("warning",message) end)
        end
        local catalog=roadside_catalog.load(catalog_entries,{
            exists=function(path) local f=io.open(modpath.."/"..path,"rb"); if f then f:close() return true end return false end,
            sidecar=function(path) local ok,t=pcall(dofile,modpath.."/"..path); return ok and t or nil end,
            registered=function(name) return core.registered_nodes[name]~=nil end,
            log=function(message) core.log("warning",message) end})
        local min=math.floor(tonumber(core.settings:get("roads_roadside_spacing_min")) or 200)
        local max=math.floor(tonumber(core.settings:get("roads_roadside_spacing_max")) or 320)
        if min<1 or max<min or max>1000 then min,max=200,320 end
        local sites_db=roadside_store.new({storage={get=function(key) local v=mod_storage:get_string(key); if v=="" then return nil end return v end,
            set=function(key,value) mod_storage:set_string(key,value) end},serialize=core.serialize,deserialize=core.deserialize})
        local function settlements_nearby(pos,radius)
            for _,kind in ipairs({"town","village"}) do
                local provider=growth_providers[kind]
                if provider then
                    local ok,result=pcall(provider.nearby,provider,{x=pos.x,y=pos.y,z=pos.z},radius,growth_policy.SETTLEMENT_CAP)
                    if not ok or type(result)~="table" then return nil end
                    if #(result.items or {})>0 then return true end
                end
            end
            return false
        end
        local roadside=roadside_service.new({catalog=catalog,sites=roadside_sites,store=sites_db,place=roadside_place,
            modpath=modpath,terrain=living_villages.terrain,jobs=controller,spacing_min=min,spacing_max=max,
            residents=function(beds,staffed) return roadside_residents.spawn(beds,{registered_entities=core.registered_entities,add_entity=core.add_entity,get_meta=core.get_meta},staffed) end,
            load_record=function(id) return growth_db:load_record(id) end,
            road_columns=function(rect,limit) return growth_service:road_columns(rect,limit) end,
            settlements_nearby=settlements_nearby,
            players=function()
                local list={}
                for _,player in ipairs(core.get_connected_players()) do
                    local feet=surface.player_feet(player)
                    if feet then list[#list+1]=feet end
                end
                return list
            end,
            emerge=function(minp,maxp,done)
                core.emerge_area(minp,maxp,function(_,_,remaining) if remaining==0 then done() end end)
            end,
            get_node=core.get_node,is_protected=function(pos) return core.is_protected(pos,"") end,classify=surface.classify,
            after=ops.after,log=function(level,message) core.log(level,message) end,
            place_engine={read_schematic=function(path) return core.read_schematic(path,{}) end,
                load_sidecar=function(path) return dofile(path) end,place_schematic=core.place_schematic,
                get_node=core.get_node,swap_node=core.swap_node,get_meta=core.get_meta,
                get_item_group=core.get_item_group,registered_nodes=core.registered_nodes,
                -- Chests are drawn by an entity that place_schematic does not spawn (#213).
                refresh_chest=function(pos,node)
                    local chests=rawget(_G,"mcl_chests")
                    if type(chests)=="table" and chests.select_and_spawn_entity then chests.select_and_spawn_entity(pos,node) end
                end}})
        roadside_hook=roadside.enqueue
        core.log("action","[roads] roadside buildings are enabled ("..#catalog.." catalog entries, spacing "..min.."-"..max..")")
    end
    -- Village spawn (#227, #228): a road that ends for good (stopped or ending at a dock) may get a
    -- Living Villages village built near its end, once, if no village or town is within 150 blocks.
    -- /roads_village_spawn asks for one by hand. roads_village_spawn=false turns all of it off.
    local spawn_store=nil
    local spawn_enabled=core.settings:get_bool("roads_village_spawn",true)==true
    local lv_api=rawget(_G,"living_villages")
    local mcl_settlements=rawget(_G,"settlements")
    if spawn_enabled and (not roadside_enabled or type(mcl_settlements)~="table" or type(mcl_settlements.create_site_plan)~="function"
        or type(mcl_settlements.place_schematics)~="function" or type(mcl_settlements.paths)~="function"
        or type(mcl_settlements.schematic_table)~="table") then
        spawn_enabled=false
        core.log("warning","[roads] village spawn is disabled: the settlements or living_villages API is missing")
    end
    if spawn_enabled then
        local spawn_sites=load("src/village_spawn_sites.lua")
        local spawn_service_module=load("src/village_spawn_service.lua")
        spawn_store=load("src/village_spawn_store.lua").new({
            storage={get=function(key) local v=mod_storage:get_string(key); if v=="" then return nil end return v end,
                set=function(key,value) mod_storage:set_string(key,value) end},
            serialize=core.serialize,deserialize=function(text) return core.deserialize(text,true) end,now=os.time,
            log=function(level,message) core.log(level,message) end})
        if spawn_store:unreadable() then
            spawn_store=nil
        else
            local spawn_service=spawn_service_module.new({store=spawn_store,sites=spawn_sites,jobs=controller,terrain=lv_api.terrain,
                settlements=mcl_settlements,
                pseudo_random=function(seed) return PseudoRandom(seed) end,
                towns_writer=function()
                    local api=rawget(_G,"towns_api")
                    if type(api)~="table" or type(api.writer)~="function" then return nil end
                    return api.writer()
                end,
                road_columns=function(rect,limit) return growth_service:road_columns(rect,limit) end,
                protected_runs=load("src/roadside_sites.lua").protected_runs,
                emerge=function(minp,maxp,done)
                    core.emerge_area(minp,maxp,function(_,_,remaining) if remaining==0 then done() end end)
                end,
                villages_nearby=function(pos,radius,limit) return villages:nearby(pos,radius,limit) end,
                gate=load("src/village_spawn_spacing.lua").new({store=spawn_store,
                    villages=function(pos,radius,limit) return villages:nearby(pos,radius,limit) end,
                    towns_present=function() return type(rawget(_G,"towns_api"))=="table" end,towns=towns}),
                after=ops.after,log=function(level,message) core.log(level,message) end})
            spawn_service:resume()
            rawget(_G,"country_roads").village_spawn=spawn_service
            local heading_vectors={{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
            road_end_hook=function(road_id,info)
                local hv=heading_vectors[(tonumber(info.local_heading) or 0)+1]
                if not hv then return end
                local ok,err=spawn_service:request({road_id=road_id,revision=info.revision,kind=info.kind,
                    pos=info.endpoint,heading={x=hv[1],z=hv[2]}})
                -- One attempt per road end: a refusal (queue_full included) is final.
                if not ok then core.log("action","[roads] village spawn not queued for "..road_id.."@"..info.revision..": "..tostring(err and err.code)) end
            end
            core.register_chatcommand("roads_village_spawn",{params="<growth-road-id> [terminal]",
                description="Try once to spawn a village near the end of a growth road",privs={server=true},
                func=function(name,param)
                    local id,kind=param:match("^%s*(%S+)%s*(%S*)%s*$")
                    if not id then return false,"Usage: /roads_village_spawn <growth-road-id> [terminal]" end
                    local status=growth_service:status(id)
                    if not status then return false,"No growth road "..id end
                    local hv=heading_vectors[(tonumber(status.local_heading) or 0)+1]
                    local ok,err=spawn_service:request({road_id=id,revision=status.revision,kind=kind=="terminal" and "terminal" or "stopped",
                        pos=status.endpoint,heading={x=hv[1],z=hv[2]}})
                    if not ok then return false,"Village spawn refused: "..tostring(err and err.reason) end
                    return true,"Village spawn queued for "..id.."@"..status.revision.."."
                end})
            core.log("action","[roads] village spawn is enabled (roads_village_spawn)")
        end
    end
    -- Village departures (#113): a second outward service whose "settlement" is a published village.
    -- It shares the store, job slot and growth hooks, so each departure is an ordinary outward road
    -- that growth adopts once verified. Living Villages stays optional: without it nothing happens.
    local departure_adapter=village_departures.new_adapter({villages=villages,towns=towns,
        towns_present=function() return type(rawget(_G,"towns_api"))=="table" end})
    local departure_service,departure_error=outward.new({jobs=controller,towns=departure_adapter,store=store,now=now,after=ops.after,
        world_config=world_config,survey=survey,start_survey=ops.start_survey,
        exit_endpoints=village_departures.new_resolver({access=access,surface=surface,ground=natural_ground,owner=outward.OWNER,log=function(l,m) core.log(l,m) end,
            load_area=function(a,b) return core.load_area(a,b) end}),
        new_planner=ops.new_planner,compose=ops.compose,start_build=ops.start_build,wrap_terrain=towns_adapter.wrap_terrain,
        save_interval=outward_ops.save_interval,growth=growth_service.hooks,log=outward_ops.log})
    if not departure_service then error("[roads] cannot initialize village departures: "..tostring(departure_error.reason)) end
    -- Local paths (#249): a third outward service, for /roads_outward paths. It shares the store and the job
    -- slot, but searches and composes a two-block-wide path to one of the town's built main roads. It
    -- records no growth seed (a path never grows) and only consults incoming growth claims.
    local path_ops=local_path.service_ops({
        roads=function(settlement_id)
            local doc,why=store:doc(settlement_id)
            if not doc then return nil,why and why.reason end
            return local_path.road_columns(doc.operations)
        end,
        inspect=function(desc)
            return connectors.inspect_published_exit(desc,{access=access,classify=surface.classify,owner=outward.OWNER,
                load=function(minp,maxp) return core.load_area(minp,maxp) end})
        end})
    local path_service,path_error=outward.new({jobs=controller,towns=towns,store=store,now=now,after=ops.after,
        world_config=world_config,survey=survey,start_survey=ops.start_survey,
        exit_endpoints=path_ops.exit_endpoints,new_planner=path_ops.new_planner,compose=path_ops.compose,
        start_build=ops.start_build,wrap_terrain=towns_adapter.wrap_terrain,save_interval=outward_ops.save_interval,
        growth={claim=growth_service.hooks.claim},log=outward_ops.log,notify=outward_ops.notify})
    if not path_service then error("[roads] cannot initialize local paths: "..tostring(path_error.reason)) end
    rawget(_G,"country_roads").paths=path_service
    -- Leaving the game normally: an outward operation whose builder has not started has written
    -- nothing, so it ends as interrupted with no writes and gives its exit and growth seed back.
    core.register_on_shutdown(function()
        for _,s in ipairs({service,departure_service,path_service}) do
            local ok,why=pcall(s.shutdown,s)
            if not ok then core.log("warning","[roads] outward shutdown failed: "..tostring(why)) end
        end
    end)
    village_slots=village_departures.new_slots({served=function(id) return departure_service:served(id) end,
        claims=function(prefix,limit) return growth_db:claims_with_prefix(prefix,limit) end})
    local departure_auto,departure_auto_error=village_departures_auto.new({enabled=village_departures_enabled,now=now,
        storage={get=function(key) local v=mod_storage:get_string(key); if v=="" then return nil end return v end,
            set=function(key,value) mod_storage:set_string(key,value) end},
        serialize=core.serialize,deserialize=function(text) return core.deserialize(text,true) end,
        connected=function()
            local names={}
            for _,player in ipairs(core.get_connected_players()) do names[#names+1]=player:get_player_name() end
            return names
        end,
        sample=function(name)
            local player=core.get_player_by_name(name)
            if not player or player:get_hp()<=0 then return nil end
            return surface.player_feet(player)
        end,
        villages=villages,service=departure_service,slots=village_slots,departures=village_departures,
        axis_override=spawn_store and function(record) return spawn_store:axis_override(record) end or nil,
        slot_busy=function() return controller.active~=nil end,
        log=function(level,message) core.log(level,message) end})
    if not departure_auto then error("[roads] cannot initialize village departures: "..tostring(departure_auto_error.reason)) end
    if village_departures_enabled then
        core.register_globalstep(function(dtime) departure_auto:step() end)
        core.log("action","[roads] village departures are enabled (roads_village_departures)")
    end
    -- Automatic initial outward roads for newly completed towns (#42). Polls Towns near
    -- online players on a timer (never from on_generated) and never backfills existing
    -- towns. On by default; set roads_outward_automatic=false to turn it off.
    local auto_enabled=core.settings:get_bool("roads_outward_automatic",true)==true
    local outward_seed=function() return core.get_mapgen_setting("seed") end
    -- Where a leftover exit's local path may lead (#250): the main road or an outlying building, in the order
    -- a seeded coin flip gives. Shared by /roads_outward paths and the automatic path phase.
    local path_destinations={service=path_service,destinations=function(settlement,desc)
        local doc=store:doc(settlement.id)
        return local_path.destinations(settlement,desc,doc and local_path.road_columns(doc.operations) or {},outward_seed())
    end}
    local auto_service,auto_error=outward_auto.new({enabled=auto_enabled,now=now,time=os.time,
        storage={get=function(key) local v=mod_storage:get_string(key); if v=="" then return nil end return v end,
            set=function(key,value) mod_storage:set_string(key,value) end},
        serialize=core.serialize,deserialize=function(text) return core.deserialize(text,true) end,
        connected=function()
            local names={}
            for _,player in ipairs(core.get_connected_players()) do names[#names+1]=player:get_player_name() end
            return names
        end,
        sample=function(name)
            local player=core.get_player_by_name(name)
            if not player or player:get_hp()<=0 then return nil end
            return surface.player_feet(player)
        end,
        towns=towns,policy=outward_policy,cardinal=outward_cardinal,service=service,
        slot_busy=function() return controller.active~=nil end,
        paths=core.settings:get_bool("roads_local_paths",true)==true and path_destinations or nil,
        seed=outward_seed,log=function(level,message) core.log(level,message) end})
    if not auto_service then error("[roads] cannot initialize automatic outward roads: "..tostring(auto_error.reason)) end
    if auto_enabled then
        core.register_globalstep(function(dtime) auto_service:step() end)
        core.log("action","[roads] automatic outward roads for new towns are enabled (roads_outward_automatic)")
    end
    outward_deps={service=service,towns=towns,policy=outward_policy,cardinal=outward_cardinal,seed=outward_seed,auto=auto_service,registration=registration,
        paths=path_destinations}
    growth_deps={service=growth_service,scheduler=proximity}
    village_deps={auto=departure_auto}
end
assert(commands.register(core,controller,surface,preview_renderer,outward_deps,growth_deps,village_deps))
core.register_on_leaveplayer(function(player)
    local name=player:get_player_name()
    preview_renderer:forget(name)
end)
core.log("action","[roads] road commands registered; outward, growth and village roads can generate terrain")
