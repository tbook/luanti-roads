-- Runs the real outward+growth services (from SRC) over a dumped world.
local A=...  -- {src, world, sim, out, n, part, parts, seed, cycles, opts}
local SRC=A.src
local function load(n) return dofile(SRC..'/'..n..'.lua') end
local W=dofile(A.sim..'/world.lua').open(A.world)
local fx=dofile(A.sim..'/fx.lua')
local raster,seam,edges,planner,plans,build,surface=load'raster',load'seam',load'edges',load'planner',load'plans',load'build',load'surface'
local dock_geometry,bridge_geometry,dock_candidates,bridge_candidates=load'dock_geometry',load'bridge_geometry',load'dock_candidates',load'bridge_candidates'
local outward,outward_store,growth,growth_store,policy=load'outward',load'outward_store',load'growth',load'growth_store',load'growth_policy'
local survey,shapes,materials,track=load'survey',load'road_shapes',load'road_materials',load'track'
assert(edges.set_raster(raster)); assert(planner.set_edges(edges)); assert(plans.set_dependencies(raster,edges))
seam.set_canonical_name(surface.canonical); planner.set_seam_dependencies(seam,raster); plans.set_seam_dependency(seam)
seam.set_classify(surface.classify); plans.set_shapes_dependency(shapes); build.set_seam_dependencies(seam,raster)
build.set_dock_dependency(dock_geometry); build.set_bridge_dependency(bridge_geometry); assert(track.set_dependencies(raster,edges))
local function copy(v) if type(v)~='table' then return v end local r={} for k,x in pairs(v) do r[k]=copy(x) end return r end
local COBBLE=materials.default.full
local kinds=setmetatable({},{__index=function(t,n) local e=surface.classify({name=n,param2=0},false); t[n]=e; return e end})
local config={world={mapgen='v7',chunksize=5,chunk_origin={x=-32,y=-32,z=-32},
  map_limits={min_x=-30912,max_x=30927,min_y=-30912,max_y=30927,min_z=-30912,max_z=30927},
  dimension_bounds={min_x=-30912,max_x=30927,min_y=-62,max_y=30927,min_z=-30912,max_z=30927},
  safe_generation_bounds={min_y=-192,max_y=30927}},
  planner={weights={slope=4,turn=2,cut=1,fill=1},road_material=COBBLE},composition={road_material=COBBLE,shapes=true}}

local function harness(anchor,dir,touched)
  local h={time=0,queue={},qn=0,nodes={},touched=touched or {},storage=fx.storage(),jobs={},edge=false,writes=0}
  function h.jobs:hold(holder) if self.active then return nil,{code='busy',reason='busy'} end self.active={holder=holder}; return self.active end
  function h.jobs:release(t) if t and self.active==t then self.active=nil return true end return false end
  local function name_at(x,y,z) local c=h.touched[x..':'..z]; if c and c[y] then return c[y] end return {name=W.name(x,y,z),param2=0} end
  h.access={get_node=function(p) local n=name_at(p.x,p.y,p.z); if n.name=='ignore' then return nil end return {name=n.name,param2=n.param2} end,
    has_metadata=function() return false end,is_protected=function() return false end,get_natural_light=function() return 15 end}
  local function has_timer() return false end
  -- Fast equivalent of surface.inspect for one column (checked by selftest).
  local function column(x,z,b)
    local t=h.touched[x..':'..z]
    local function ent(y) if t and t[y] then return surface.classify(t[y],false) end return kinds[W.name(x,y,z)] end
    local ground,blocked,blockers
    blockers={}
    if ent(b.max_y).kind~='air' then return {status='unknown',reason='outdoor daylight unavailable'} end
    for y=b.max_y,b.min_y,-1 do
      local e=ent(y)
      if e.kind=='unknown' then return {status='unknown',reason='outdoor daylight unavailable'} end
      if e.kind=='natural' then ground=y break
      elseif e.kind=='water' or e.kind=='obstacle' then
        blocked=blocked or (e.kind=='water' and 'water' or 'structure')
        if #blockers<2 then blockers[#blockers+1]={y=y,kind=e.kind,material=e.material,param2=0} end
      end
    end
    if not ground or ground-3<b.min_y or ground+5>b.max_y then return {status='unknown',reason='incomplete or clipped surface window'} end
    local band={}
    -- Only the real survey's band (-3..+5 around the ground): src/surface.lua reads no more.
    for o=-3,5 do local e=ent(ground+o); band[o]={kind=e.kind,material=e.material,node_param2=e.node_param2,protected=false} end
    if A.wet and blocked=='water' and blockers[1].y-ground<=A.wet and (not blockers[2] or blockers[2].kind=='water') then blocked=nil end
    local material=band[0].material
    return {status=blocked or 'ok',ground_y=ground,material=material,fill_material=material=='mcl_core:grass_path' and 'mcl_core:dirt' or material,
      band=band,blockers=blockers,reason=blocked and 'obstruction above ground' or nil}
  end
  h.column=column
  function h.after(d,fn) h.qn=h.qn+1; h.queue[#h.queue+1]={at=h.time+d,fn=fn,order=h.qn} end
  function h.step()
    local bi; for i,q in ipairs(h.queue) do local b=h.queue[bi]; if not b or q.at<b.at or (q.at==b.at and q.order<b.order) then bi=i end end
    if not bi then return false end
    local t=table.remove(h.queue,bi); if t.at>h.time then h.time=t.at end t.fn(); return true
  end
  function h.until_(p) while not p() do if not h.step() then return p() end end return true end
  function h.start_survey(a,b,owner,cfg)
    local plan,err=survey.plan(a,b,cfg.world or cfg); if not plan then return nil,err end
    local cb=plan.chunk_bounds
    if cb.min_x<W.lo or cb.max_x>W.hi or cb.min_z<W.lo or cb.max_z>W.hi then h.edge=true; return nil,{code='edge_of_dump',reason='edge of dump'} end
    local bounds=copy(cb)
    local cache={}
    local terrain={version=1,bounds=bounds,owner=owner,get_column=function(x,z)
      if x<bounds.min_x or x>bounds.max_x or z<bounds.min_z or z>bounds.max_z then return {status='outside'} end
      local r=cache[x]; if not r then r={}; cache[x]=r end
      local c=r[z]; if not c then c=column(x,z,bounds); r[z]=c end return c end}
    terrain.get_node=h.access.get_node
    return {status=function() return {status='succeeded',terrain=terrain,metrics={}} end,cancel=function() end}
  end
  h.survey={plan=function(a,b,c) return survey.plan(a,b,c.world or c) end}
  function h.start_build(plan,done,guard)
    return build.new(plan,{now=function() return h.time end,guard=guard,after=h.after,load=function() end,access=h.access,classify=surface.classify,
      trunks=surface.trunk_nodes,has_timer=has_timer,write=function(p,n) h.writes=h.writes+1
        local k=p.x..':'..p.z; h.touched[k]=h.touched[k] or {}; h.touched[k][p.y]={name=n.name,param2=n.param2 or 0} end},done)
  end
  local function new_planner(t,r,c) c.dock_geometry,c.dock_classify=dock_geometry,surface.classify; local j,e=planner.new(t,r,c); if j and r.terminal_dock then h.dockjobs=h.dockjobs or {}; h.dockjobs[#h.dockjobs+1]=j end if j and not r.terminal_dock and not r.bridge then h.jobsx=h.jobsx or {}; h.jobsx[#h.jobsx+1]=j end return j,e end
  local function compose(t,r,c) c.dock_geometry,c.dock_classify=dock_geometry,surface.classify; c.bridge_geometry,c.bridge_classify=bridge_geometry,surface.classify
    c.marker_node='mcl_walls:diorite_0'; return plans.compose(t,r,c) end
  h.growth_store=growth_store.new({storage=h.storage,serialize=fx.serialize,deserialize=fx.deserialize,now=function() return 1000+h.time end})
  h.store=outward_store.new({storage=h.storage,serialize=fx.serialize,deserialize=fx.deserialize,now=function() return 1000+h.time end})
  local service
  h.growth=assert(growth.new({policy=policy,providers={},attachments={},destination_unavailable=function() end,store=h.growth_store,jobs=h.jobs,
    now=function() return h.time end,after=h.after,raster=raster,seam=seam,access=h.access,has_timer=has_timer,classify=surface.classify,load_area=function() end,
    world_config=function() return config end,survey=h.survey,start_survey=h.start_survey,new_planner=new_planner,compose=compose,
    dock_candidates=dock_candidates,bridge_candidates=bridge_candidates,bridge_geometry=bridge_geometry,track=track,start_build=h.start_build,
    save_interval=function() return 5.3 end,find_operation=function(id) return service and service:operation(id) end,log=function() end}))
  local D={api_version=1,settlement_id='auto:0:0',exit_id='x',source='test',direction=dir,anchor=copy(anchor),columns={{x=anchor.x,z=anchor.z},{x=anchor.x,z=anchor.z+1}},
    length=3,profile={{y=anchor.y,name=COBBLE,param2=0}},center=copy(anchor),town_type='village'}
  local towns={settlement=function(_,id) return {id=id} end,exit=function() return copy(D) end,writer=function() end,overlay=function() return {} end,
    recheck=function() return true end,new_guard=function() return function() return 'ok' end end}
  service=assert(outward.new({jobs=h.jobs,towns=towns,store=h.store,now=function() return h.time end,after=h.after,world_config=function() return config end,
    survey=h.survey,start_survey=h.start_survey,exit_endpoints=function(t,d,target)
      local c1,c2=t.get_column(anchor.x,anchor.z),t.get_column(target.x,target.z)
      if c1.status~='ok' or c2.status~='ok' then return nil,{code='invalid_endpoint',reason='endpoint '..c1.status..'/'..c2.status} end
      local function e(x,y,z) return {requested={x=x,y=y+.5,z=z},ground={x=x,y=y,z=z},resolved={x=x,y=y,z=z}} end
      return {start=e(anchor.x,c1.ground_y,anchor.z),goal=e(target.x,c2.ground_y,target.z)} end,
    new_planner=new_planner,compose=compose,start_build=h.start_build,wrap_terrain=function(t) return t end,save_interval=function() return 5.3 end,
    growth=h.growth.hooks,log=function() end}))
  h.outward=service
  return h
end

local rng={s=A.seed or 1}
local function rand(n) rng.s=(rng.s*1103515245+12345)%2147483648; return math.floor(rng.s/65536)%n end
local DIRS={{x=1,z=0},{x=0,z=1},{x=-1,z=0},{x=0,z=-1}}
local out=assert(io.open(A.out,'w'))
local clock=os.clock
local lastE
local starts,tried=0,0
while starts<A.n and tried<A.n*60 do
  tried=tried+1
  -- start with at least 560 nodes of room ahead, 130 to each side
  local d=DIRS[rand(4)+1]
  local span=W.hi-W.lo+1
  local along=W.lo+120+rand(span-120-560); local across=W.lo+200+rand(span-400)
  if d.x+d.z<0 then along=W.lo+W.hi-along end
  local x,z=d.x~=0 and along or across, d.x~=0 and across or along
  local probe=harness({x=x,y=0,z=z},d)
  local c=probe.column(x,z,{min_y=-32,max_y=127})
  if c.status=='ok' and c.ground_y>=1 and c.ground_y<=70 then
    starts=starts+1
    if (starts-1)%A.parts==A.part then
      local t0=clock()
      local h=harness({x=x,y=c.ground_y,z=z},d)
      -- chasm=W: cut a dry W-wide, 8-deep gap across the road's path 90 nodes ahead (checks a bridge can be built at all).
      if A.chasm then
        for al=90,90+A.chasm-1 do for ac=-40,40 do
          local cx,cz=x+d.x*al-d.z*ac,z+d.z*al+d.x*ac
          local g=h.column(cx,cz,{min_y=-32,max_y=127}).ground_y
          if g then local t={}; for y=g-7,127 do t[y]={name='air',param2=0} end h.touched[cx..':'..cz]=t end
        end end
      end
      local ok,err=h.outward:start({settlement_id='auto:0:0',exit_id='x',requester='a',policy={version=1,seed=1},
        candidates={{x=x+64*d.x,z=z+64*d.z},{x=x+48*d.x,z=z+48*d.z},{x=x+32*d.x,z=z+32*d.z}}})
      local st
      if ok then h.until_(function() return h.outward:status()==nil end); st=h.outward:status('auto:0:0') end
      if not st or st.state~='built' then
        out:write(string.format('START_FAIL\t%d\t%d\t%d\t%s\n',starts,x,z,st and st.error and st.error.code or tostring(err and err.code)))
      else
        local id,aerr=h.growth:adopt(st.op_id,'a')
        if not id then out:write(string.format('START_FAIL\t%d\t%d\t%d\tadopt:%s\n',starts,x,z,aerr.code)) else
          local n,final,why=0,'max',''
          local counts={}
          local function count(k,v) counts[k]=(counts[k] or 0)+(v or 1) end
          local e0=h.growth_store:road(id).endpoint
          local pts={}
          while n<A.cycles do
            local e1=h.growth_store:road(id).endpoint
            h.jobsx={}
            h.dockjobs={}
            local ok2,xerr=h.growth:extend(id,'a')
            if ok2 then h.until_(function() return h.growth.active==nil end) end
            local r=h.growth_store:road(id); lastE=r.endpoint
            local a=r.attempts[#r.attempts]
            if h.edge then final='edge' break end
            n=n+1
            local tg={}
            for _,t in ipairs(a and a.targets or {}) do
              tg[#tg+1]=t.kind..(t.length or '')..'='..t.outcome..'('..(t.expansions or 0)..')'
              count('target:'..t.kind..':'..t.outcome)
              if t.partial then count('target:partial:segment') end
            end
            if a and a.bridge and a.bridge.ran then
              count('bridge:ran'); count('bridge:sites',a.bridge.sites or 0); count('bridge:qualified',a.bridge.qualified or 0)
              for k,v in pairs(a.bridge.rejections or {}) do count('bridge:reject:'..k,v) end
            end
            local e2=r.endpoint
            if a and a.outcome=='built' then
              local rec=h.growth_store:load_record(r.last_segment_id)
              if rec and rec.track then
                local lo,hi=1e9,-1e9
                for _,p in ipairs(rec.track.path) do lo=math.min(lo,p.y); hi=math.max(hi,p.y) end
                count('track:nodes',#rec.track.path); count('track:climb',hi-lo)
                -- Footbridges: each run of deck, over water or open air (by the node under its first plank).
                local run,wet=0,false
                for i=1,#rec.track.path+1 do
                  local c=rec.track.path[i]
                  if c and c.deck then
                    -- Over water when the untouched world has water at the plank or under it.
                    if run==0 then wet=W.name(c.x,c.y,c.z):find('water')~=nil or W.name(c.x,c.y-1,c.z):find('water')~=nil end
                    run=run+1
                  elseif run>0 then count('fb:built'); count('fb:cells',run); count('fb:'..(wet and 'water' or 'air')); run=0 end
                end
              end
            end
            out:write(string.format('CYCLE\t%d\t%d\t%s\t%d,%d,%d\t%d,%d,%d\t%d\t%s\t%s\n',starts,n,r.state,e1.x,e1.y,e1.z,e2.x,e2.y,e2.z,a and a.expansions or 0,table.concat(tg,' '),tostring(a and a.reason)))
            if r.state=='stopped' then for _,j in ipairs(h.dockjobs) do for k,v in pairs(j.metrics.rejections) do count('dockrej:'..k,v) end end end
            if a and a.outcome=='built' and a.dock and a.dock.landing then count('dock:built:'..(a.dock.restart and (a.dock.restart.back..'/'..a.dock.restart.side) or 'normal')) end
            if r.state=='stopped' and a and a.dock and a.dock.ran then
              local dk=a.dock
              count('dock:ran'); count('dock:considered',dk.considered); count('dock:live_sites',dk.sites); count('dock:boat_rejected',dk.boat_rejected)
              count('dock:qualified',dk.qualified)
              for k,v in pairs(dk.reasons or {}) do count('dock:why:'..k,v) end
              if (dk.qualified or 0)==0 then count('dock:noqualified') end
              for _,rt in ipairs(dk.routes or {}) do count('dock:route:'..tostring(rt.code)) if rt.code=='composition_failed' then count('dock:compose:'..tostring(rt.reason):sub(1,60)) end end
            end
            if r.state=='stopped' then for _,j in ipairs(h.jobsx) do for k,v in pairs(j.metrics.rejections) do count('reject:'..k,v) end end end
            if r.state~='open' then final=r.state; why=r.stop and r.stop.code or ''; break end
            if not ok2 then final='refused'; why=xerr.code break end
          end
          local e=id and h.growth_store:road(id).endpoint or lastE
          if why~='' then count('stop:'..why) end
          local f={'ROAD','start='..starts,'x='..x,'z='..z,'dx='..d.x,'dz='..d.z,'final='..final,'why='..tostring(why),'cycles='..n,
            'adv='..((e.x-e0.x)*d.x+(e.z-e0.z)*d.z),'writes='..h.writes,string.format('cpu=%.2f',clock()-t0),'ex='..e.x,'ez='..e.z}
          for k,v in pairs(counts) do f[#f+1]=k..'='..v end
          out:write(table.concat(f,'\t'),'\n')
        end
      end
      out:flush()
    end
  end
end
out:write('END\n'); out:close()
