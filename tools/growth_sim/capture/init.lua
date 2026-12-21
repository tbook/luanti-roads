local R=tonumber(core.settings:get('dump_r') or 6)
local lo,hi=-32-80*R,47+80*R
local ylo,yhi=-32,207
local pal,list={}, {}
local wp=core.get_worldpath()
local chunks={}
for cx=lo,hi,80 do for cz=lo,hi,80 do for cy=ylo,yhi,80 do chunks[#chunks+1]={x=cx,y=cy,z=cz} end end end
local done,i,inflight=0,0,0
local t0=core.get_us_time()
local function id(cid)
  local v=pal[cid]; if v then return v end
  local name=core.get_name_from_content_id(cid)
  if #list>=250 then v=250 else list[#list+1]=name; v=#list end
  pal[cid]=v; return v
end
local function dump()
  local f=io.open(wp..'/nodes.bin','wb')
  local buf={}
  for _,c in ipairs(chunks) do
    core.load_area(c,{x=c.x+79,y=c.y+79,z=c.z+79})
    local vm=core.get_voxel_manip()
    local e1,e2=vm:read_from_map(c,{x=c.x+79,y=c.y+79,z=c.z+79})
    local a=VoxelArea:new{MinEdge=e1,MaxEdge=e2}
    vm:get_data(buf)
    -- order: x, z, y (column strings of 80 bytes)
    local out={}
    for x=c.x,c.x+79 do for z=c.z,c.z+79 do
      local b={}
      for y=c.y,c.y+79 do b[#b+1]=string.char(id(buf[a:index(x,y,z)])) end
      out[#out+1]=table.concat(b)
    end end
    f:write(table.concat(out))
  end
  f:close()
  local p=io.open(wp..'/palette.txt','w'); for _,n in ipairs(list) do p:write(n,'\n') end; p:close()
  local m=io.open(wp..'/meta.txt','w'); m:write(lo,' ',hi,' ',ylo,' ',yhi,'\n'); m:close()
  core.log('action','DUMP_DONE '..(core.get_us_time()-t0)/1e6)
  core.request_shutdown()
end
local function nextc()
  while inflight<4 and i<#chunks do
    i=i+1; inflight=inflight+1
    local c=chunks[i]
    core.emerge_area(c,{x=c.x+79,y=c.y+79,z=c.z+79},function(_,_,left)
      if left==0 then inflight=inflight-1; done=done+1
        if done%50==0 then core.log('action','DUMP_PROGRESS '..done..'/'..#chunks..' '..(core.get_us_time()-t0)/1e6) end
        if done==#chunks then core.after(5,dump) else nextc() end
      end
    end)
  end
end
core.after(3,nextc)
