-- SPDX-License-Identifier: GPL-3.0-or-later
-- Lifecycle orchestration with an injected bounded discovery job. Geometry and
-- real construction are independently exercised by dock_construction.lua.
local fixture = dofile('tests/growth_fixture.lua')
local calls, cancelled = 0, false
local discovery = {}
function discovery.new_cycle() return {} end
function discovery.new()
    calls = calls + 1
    local job = {metrics={sites=12,observations=50}, candidates={}}
    function job:step() self.status='succeeded'; return self end
    function job:cancel() cancelled=true end
    return job
end
local function fail_land(h)
    h.planner_wrap = function(_, config)
        return {step=function() return {status='failed', error={code='bounded_no_route',reason='unreachable'},
            metrics={expansions=10}} end, cancel=function() end}
    end
end
do
    local h=fixture.harness({dock_candidates=discovery})
    local id=h.adopted(); h.writes=0; calls=0
    h.compose_script=function() error('broken composer') end
    assert(h.run_cycle(id)); assert(calls==0 and h.writes==0 and h.road(id).stop.code=='composition_exception')
end
do
    local h=fixture.harness({dock_candidates=discovery})
    local id=h.adopted(); h.writes=0; calls=0
    h.compose_script=function() return nil,{code='composition_budget',reason='allocation limit'} end
    assert(h.run_cycle(id)); assert(calls==0 and h.writes==0 and h.road(id).stop.code=='composition_budget')
end
do
    local h=fixture.harness({dock_candidates=discovery})
    local id=h.adopted(); h.writes=0; calls=0
    h.providers.town={nearby=function() return {items={{version=1,kind='town',id='t',approach_id='t/w',
        position={x=192,y=0,z=0},direction={x=-1,z=0},revision=1}},truncation='none'} end}
    h.attachments.town={resolve=function() error('broken provider') end}
    assert(h.run_cycle(id)); assert(calls==0 and h.writes==0 and h.road(id).stop.code=='attachment_failed')
end
do
    local h=fixture.harness({dock_candidates=discovery})
    local id=h.adopted(); calls=0
    assert(h.run_cycle(id)); assert(calls==0 and h.road(id).state=='open')
end
do
    local h=fixture.harness({dock_candidates=discovery})
    local id=h.adopted(); h.writes=0; calls=0; fail_land(h)
    assert(h.run_cycle(id)); local status=assert(h.growth:status(id))
    assert(calls==1 and h.writes==0 and status.state=='stopped')
    assert(status.dock.ran and status.dock.sites==12 and status.dock.qualified==0)
    assert(status.dock.remaining_expansions==12000 and status.dock.observations==50)
end
-- The search diagnostics (#167) reach the growth status and the status command.
do
    local detailed = {}
    function detailed.new_cycle() return {} end
    function detailed.new()
        local job = {metrics={sites=5,observations=1234,considered=40,boat_rejected=7,deferred=2,truncated=true}, candidates={}}
        function job:step() self.status='succeeded'; return self end
        function job:cancel() end
        return job
    end
    local h=fixture.harness({dock_candidates=detailed})
    local id=h.adopted(); h.writes=0; fail_land(h)
    assert(h.run_cycle(id)); local status=assert(h.growth:status(id))
    local d=status.dock
    assert(d.sites==5 and d.considered==40 and d.boat_rejected==7 and d.deferred==2 and d.truncated==true and d.rejected==5)
    local registered = {}
    assert(dofile('src/commands.lua').register({register_chatcommand = function(name, def) registered[name] = def end,
        get_player_by_name = function() return nil end}, h.jobs, dofile('src/surface.lua'), nil, nil, {service = h.growth}))
    local _, text = registered.roads_grow.func('admin', 'status '..id)
    assert(text:find('40 lattice positions considered, 5 read live; 7 rejected for boat water, 2 tried late', 1, true)
        and text:find('truncated by the observation budget', 1, true), text)
end
do
    local h=fixture.harness({dock_candidates=discovery})
    local id=h.adopted(); h.writes=0; calls=0; fail_land(h)
    local original, n=h.survey.plan,0
    h.survey.plan=function(a,b,c)
        n=n+1
        if n==2 then
            local chunks={}; for i=1,97 do chunks[i]={ix=1000+i,iy=0,iz=0} end
            return {chunks=chunks,chunk_count=#chunks,requested_bounds={min_x=0,max_x=1,min_z=0,max_z=1}}
        end
        return original(a,b,c)
    end
    assert(h.run_cycle(id)); assert(calls==0 and h.writes==0 and h.road(id).stop.code=='survey_budget')
end
do
    local h=fixture.harness({dock_candidates=discovery})
    local id=h.adopted(); h.writes=0; fail_land(h); cancelled=false
    assert(h.growth:extend(id,'admin'))
    assert(h.run_until(function() return h.growth.active and h.growth.active.stage=='dock_discovery' end))
    assert(h.growth:cancel(id,'admin')); h.run()
    assert(cancelled and h.writes==0 and h.road(id).state=='stopped')
end
do
    local with_candidate={new_cycle=discovery.new_cycle, new=function()
        return {step=function() return {status='succeeded',metrics={sites=1,observations=1},
            candidates={{landing={x=60,y=1,z=0}}}} end, cancel=function() end}
    end}
    local h=fixture.harness({dock_candidates=with_candidate})
    local id=h.adopted(); h.writes=0; fail_land(h)
    local dock_planners=0
    h.on_planner=function(_,request) if request.terminal_dock then dock_planners=dock_planners+1 end end
    assert(h.growth:extend(id,'admin'))
    assert(h.run_until(function() return h.growth.active and h.growth.active.stage=='dock_discovery' end))
    local p=h.growth.active.patch.preserved[1]
    h.set(p.x,p.y,p.z,{name='air',param2=0})
    h.run_until(function() return not h.growth.active end)
    assert(h.writes==0 and h.builds==0 and dock_planners==0 and h.road(id).stop.code=='seam_changed')
end
do
    local real=dofile('src/dock_candidates.lua')
    local h=fixture.harness({dock_candidates=real})
    local id=h.adopted(); h.writes=0
    for x=61,180 do for z=-40,40 do h.set(x,0,z,{name='mcl_core:water_source',param2=0}) end end
    h.column_override=function(x) if x>=61 then return {status='water',reason='water'} end end
    local dock_searches=0
    h.planner_wrap=function(job, config, request)
        if request.terminal_dock then
            dock_searches=dock_searches+1
            assert(config.max_expansions<=4000)
            if dock_searches==1 then
                return {step=function() return {status='failed',error={code='bounded_no_route',reason='unreachable'},
                    metrics={expansions=25}} end, cancel=function() end}
            end
        end
        return job
    end
    assert(h.run_cycle(id))
    local s=assert(h.growth:status(id))
    assert(s.state=='terminal', tostring(s.stop and s.stop.code)..': '..tostring(s.stop and s.stop.reason)..' searches '..dock_searches..' routes '..#s.dock.routes)
    assert(s.result=='port' and s.dock.landing and s.dock.tip and h.builds==1 and h.writes>0)
    assert(dock_searches==2 and s.dock.routes[1].code=='bounded_no_route' and s.dock.routes[2].code=='composed')
    h.restart(); s=assert(h.growth:status(id)); assert(s.state=='terminal')
    local line=assert(h.growth:preview(id)); assert(dofile('src/preview.lua').sample(line))
    assert(line[#line].x==s.completion.location.x and line[#line].z==s.completion.location.z)
    assert(not h.growth:extend(id,'admin') and not h.growth:retry(id,'admin'))
end
do
    local h=fixture.harness({dock_candidates=dofile('src/dock_candidates.lua')})
    local id=h.adopted(); h.writes=0
    for x=61,180 do for z=-40,40 do h.set(x,0,z,{name='mcl_core:water_source',param2=0}) end end
    h.column_override=function(x) if x>=61 then return {status='water',reason='water'} end end
    local n=0
    h.planner_wrap=function(job, config, request)
        if not request.terminal_dock then return job end
        n=n+1
        return {step=function() return {status='failed',error={code='bounded_no_route',reason='unreachable'},
            metrics={expansions=30}} end,cancel=function() end}
    end
    assert(h.run_cycle(id)); local s=assert(h.growth:status(id))
    assert(s.state=='stopped' and n==3 and #s.dock.routes==3 and s.dock.used_expansions==90)
    assert(h.writes==0 and h.builds==0 and s.dock.observations<=200000)
end
do
    local h=fixture.harness({dock_candidates=dofile('src/dock_candidates.lua')})
    local id=h.adopted(); h.writes=0
    for x=61,180 do for z=-40,40 do h.set(x,0,z,{name='mcl_core:water_source',param2=0}) end end
    h.column_override=function(x) if x>=61 then return {status='water',reason='water'} end end
    local n=0
    h.compose_script=function(_,route)
        assert(route.request.terminal_dock); n=n+1
        return nil,{code='composition_budget',reason='allocation limit'}
    end
    assert(h.run_cycle(id)); local s=assert(h.growth:status(id))
    assert(s.state=='stopped' and s.stop.code=='composition_budget' and n==1 and h.writes==0 and h.builds==0)
end
do
    local h=fixture.harness({dock_candidates=dofile('src/dock_candidates.lua')})
    local id=h.adopted(); h.writes=0
    local endpoint=h.road(id).endpoint
    for x=endpoint.x+2,endpoint.x+100 do for z=-40,40 do
        h.set(x,0,z,{name='mcl_core:water_source',param2=0})
    end end
    h.column_override=function(x) if x>=endpoint.x+2 then return {status='water',reason='water'} end end
    h.planner_wrap=function(job,config,request)
        if not request.terminal_dock then return {step=function() return {status='failed',
            error={code='bounded_no_route',reason='test fallback'},metrics={expansions=1}} end,cancel=function() end} end
        return job
    end
    assert(h.run_cycle(id)); local status=assert(h.growth:status(id))
    assert(status.state=='terminal',tostring(status.stop and status.stop.code)..': '..tostring(status.stop and status.stop.reason))
    assert(status.result=='port' and h.writes>0)
    h.restart(); status=assert(h.growth:status(id)); assert(status.state=='terminal')
    local line=assert(h.growth:preview(id)); assert(dofile('src/preview.lua').sample(line))
    assert(line[#line].x==status.completion.location.x)
end
-- A dock budget failure keeps the land route error as the stop reason; the
-- budget is recorded in the dock details without a source path.
local function budget_discovery(code, reason)
    local budget = {}
    function budget.new_cycle() return {} end
    function budget.new()
        calls = calls + 1
        local job = {metrics={sites=12,observations=200000}}
        function job:step() self.status='failed'; self.error={code=code,reason=reason}; return self end
        function job:cancel() end
        return job
    end
    return budget
end
do
    local h=fixture.harness({dock_candidates=budget_discovery('observation_budget','observation_budget: dock observation budget exhausted')})
    local id=h.adopted(); h.writes=0; calls=0; fail_land(h)
    assert(h.run_cycle(id)); local status=assert(h.growth:status(id))
    assert(calls==1 and h.writes==0 and status.state=='stopped')
    assert(status.stop.code=='bounded_no_route', tostring(status.stop.code))
    assert(status.dock.code=='observation_budget' and status.dock.observations==200000)
    assert(status.dock.reason and not status.dock.reason:find('%.lua'), tostring(status.dock.reason))
    local attempts=h.road(id).attempts
    local last=attempts[#attempts]
    assert(last.code=='bounded_no_route' and last.dock.code=='observation_budget')
end
do
    local h=fixture.harness({dock_candidates=budget_discovery('inspection_failed','dock inspection broke')})
    local id=h.adopted(); h.writes=0; calls=0; fail_land(h)
    assert(h.run_cycle(id)); local status=assert(h.growth:status(id))
    assert(calls==1 and h.writes==0 and status.state=='stopped')
    assert(status.stop.code=='inspection_failed' and status.dock.code==nil)
end
print('ok - dock fallback lifecycle and cancellation')
