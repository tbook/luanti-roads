-- Lazy reader of a dumped world. Column strings of 80 bytes per chunk, order x,z,y.
local W={}
function W.open(dir)
  local w={}
  local m=io.open(dir..'/meta.txt'); local lo,hi,ylo,yhi=m:read('*n','*n','*n','*n'); m:close()
  w.lo,w.hi,w.ylo,w.yhi=lo,hi,ylo,yhi
  local names={}; for l in io.lines(dir..'/palette.txt') do names[#names+1]=l end
  names[250]=names[250] or 'overflow:unknown'
  w.names=names
  local n=(hi-lo+1)/80; local ny=(yhi-ylo+1)/80
  local f=assert(io.open(dir..'/nodes.bin','rb'))
  local size=80*80*80
  local cache={}
  local function chunk(cx,cy,cz)
    local id=(cx*n+cz)*ny+cy
    local c=cache[id]; if c then return c end
    f:seek('set',id*size); c=f:read(size); cache[id]=c; return c
  end
  local floor=math.floor
  function w.name(x,y,z)
    if y<ylo then return 'mcl_core:stone' elseif y>yhi then return 'air' end
    if x<lo or x>hi or z<lo or z>hi then return 'ignore' end
    local ax,ay,az=x-lo,y-ylo,z-lo
    local c=chunk(floor(ax/80),floor(ay/80),floor(az/80))
    return names[c:byte((ax%80)*6400+(az%80)*80+(ay%80)+1)]
  end
  return w
end
return W
