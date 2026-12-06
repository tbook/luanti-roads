-- SPDX-License-Identifier: GPL-3.0-or-later
local shapes=dofile('src/road_shapes.lua')
local function at(layout,x,z)
    for _,p in ipairs(layout) do if p.x==x and p.z==z then return p end end
    error('missing column')
end
local function layout(columns) return assert(shapes.layout(columns)) end

local flat=layout({{x=0,y=0,z=0},{x=1,y=0,z=0}})
assert(at(flat,0,0).name=='mcl_core:cobble' and at(flat,1,0).name=='mcl_core:cobble')
local grade=layout({{x=0,y=0,z=0},{x=1,y=1,z=0},{x=2,y=1,z=0}})
assert(at(grade,0,0).name=='mcl_core:cobble')
assert(at(grade,1,0).name=='mcl_stairs:slab_cobble')
assert(at(grade,2,0).name=='mcl_core:cobble')

-- Two adjacent rises need a stair between the lower full block and upper slab.
for _,d in ipairs({{1,0,1},{0,1,0},{-1,0,3},{0,-1,2}}) do
    local ramp=layout({{x=0,y=0,z=0},{x=d[1],y=1,z=d[2]}, {x=2*d[1],y=2,z=2*d[2]}})
    local middle=at(ramp,d[1],d[2])
    assert(middle.name=='mcl_stairs:stair_cobble' and middle.param2==d[3])
    assert(at(ramp,2*d[1],2*d[2]).name=='mcl_stairs:slab_cobble')
end

-- A whole three-node-wide transition receives slabs, including its side edges.
local wide={}
for x=0,2 do for z=-1,1 do wide[#wide+1]={x=x,y=x==0 and 0 or 1,z=z} end end
local built=layout(wide)
for z=-1,1 do
    assert(at(built,0,z).name=='mcl_core:cobble')
    assert(at(built,1,z).name=='mcl_stairs:slab_cobble')
    assert(at(built,2,z).name=='mcl_core:cobble')
end

-- A stair's side includes its high half: a low full block alongside that
-- half would leave a whole-node discontinuity and must not be accepted.
local side,side_error=shapes.layout({{x=0,y=0,z=0,locked=true},
    {x=1,y=1,z=0},{x=2,y=2,z=0},{x=1,y=0,z=1,locked=true}})
assert(not side and side_error=='no compatible layout found')

-- A turning contour is checked in both axes, not just along a centerline.
local bend=layout({{x=0,y=0,z=0},{x=1,y=1,z=0},{x=1,y=1,z=1},{x=0,y=0,z=1}})
assert(at(bend,1,0).name=='mcl_stairs:slab_cobble')
assert(at(bend,1,1).name=='mcl_stairs:slab_cobble')

-- Two locked columns keep full blocks even across a one-node step; a locked
-- column next to an unlocked one remains constrained.
local locked_step=layout({{x=0,y=0,z=0,locked=true},{x=1,y=1,z=0,locked=true}})
assert(at(locked_step,0,0).name=='mcl_core:cobble' and at(locked_step,1,0).name=='mcl_core:cobble')
local locked_mixed,mixed_why=shapes.layout({{x=0,y=0,z=0,locked=true},{x=1,y=2,z=0}})
assert(locked_mixed==nil and mixed_why=='no compatible layout found')
-- Unlocked step between locked full tails: the locked pair is fixed, the unlocked
-- high-side column is shaped.
local tailed=layout({{x=0,y=0,z=0,locked=true},{x=1,y=0,z=0},{x=2,y=1,z=0},{x=3,y=1,z=0,locked=true}})
assert(at(tailed,0,0).name=='mcl_core:cobble' and at(tailed,3,0).name=='mcl_core:cobble')
assert(at(tailed,2,0).name=='mcl_stairs:slab_cobble')
assert(not shapes.layout({{x=0,y=0,z=0},{x=0,y=1,z=0}}))
local negative_zero=-1/math.huge
assert(not shapes.layout({{x=0,y=0,z=0},{x=negative_zero,y=1,z=0}}))
local zero_edge=layout({{x=negative_zero,y=0,z=0},{x=1,y=1,z=0}})
assert(at(zero_edge,1,0).name=='mcl_stairs:slab_cobble')
assert(not shapes.layout({{x=0,y=0/0,z=0}}))
local oversized={}
for i=1,50001 do oversized[i]=false end
local rejected,limit_error=shapes.layout(oversized)
assert(not rejected and limit_error=='invalid or oversized surface')
local reordered=layout({{x=2,y=1,z=0},{x=0,y=0,z=0},{x=1,y=1,z=0}})
for i,p in ipairs(grade) do
    assert(p.x==reordered[i].x and p.y==reordered[i].y and p.z==reordered[i].z
        and p.name==reordered[i].name and p.param2==reordered[i].param2)
end
print('ok - bounded road shape layout')
