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
-- A fixed slab (locked with name and param2) yields exactly that shape, and
-- its unlocked neighbours are shaped to fit it.
local fixed_slab=layout({{x=0,y=0,z=0},
    {x=1,y=1,z=0,locked=true,name='mcl_stairs:slab_cobble',param2=0},
    {x=2,y=1,z=0}})
assert(at(fixed_slab,1,0).name=='mcl_stairs:slab_cobble' and at(fixed_slab,1,0).param2==0)
assert(at(fixed_slab,0,0).name=='mcl_core:cobble')
assert(at(fixed_slab,2,0).name=='mcl_core:cobble')

-- A fixed stair keeps its facing; the neighbour on its high side is forced to
-- a slab, as in the unlocked ramp above.
for _,d in ipairs({{1,0,1},{0,1,0},{-1,0,3},{0,-1,2}}) do
    local fixed_ramp=layout({{x=0,y=0,z=0},
        {x=d[1],y=1,z=d[2],locked=true,name='mcl_stairs:stair_cobble',param2=d[3]},
        {x=2*d[1],y=2,z=2*d[2]}})
    local middle=at(fixed_ramp,d[1],d[2])
    assert(middle.name=='mcl_stairs:stair_cobble' and middle.param2==d[3])
    assert(at(fixed_ramp,2*d[1],2*d[2]).name=='mcl_stairs:slab_cobble')
    assert(at(fixed_ramp,0,0).name=='mcl_core:cobble')
end

-- A fixed stair whose neighbour cannot fit the half-node rule is rejected.
local fixed_bad_neighbour,fixed_bad_why=shapes.layout({{x=0,y=0,z=0},
    {x=1,y=1,z=0,locked=true,name='mcl_stairs:stair_cobble',param2=1},
    {x=2,y=0,z=0}})
assert(fixed_bad_neighbour==nil and fixed_bad_why=='no compatible layout found')

-- Fixed shapes that match no candidate are rejected.
local _,unknown_why=shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_stairs:stair_cobble',param2=4}})
assert(unknown_why=='no candidate for fixed shape')
_,unknown_why=shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_stairs:slab_cobble',param2=1}})
assert(unknown_why=='no candidate for fixed shape')
_,unknown_why=shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_core:stone',param2=0}})
assert(unknown_why=='no candidate for fixed shape')
-- A fixed shape must be locked and carry a string name and integer param2.
assert(select(2,shapes.layout({{x=0,y=0,z=0,name='mcl_stairs:slab_cobble',param2=0}}))=='invalid surface column')
assert(select(2,shapes.layout({{x=0,y=0,z=0,locked=true,name='mcl_stairs:slab_cobble'}}))=='invalid surface column')

-- Two adjacent fixed columns are accepted, as two locked full blocks are today.
local fixed_pair=layout({{x=0,y=0,z=0,locked=true,name='mcl_core:cobble',param2=0},
    {x=1,y=1,z=0,locked=true,name='mcl_stairs:slab_cobble',param2=0}})
assert(at(fixed_pair,0,0).name=='mcl_core:cobble' and at(fixed_pair,1,0).name=='mcl_stairs:slab_cobble')
-- A recorded slab behind a full-block end, then a one-node drop past the locked
-- join. The strict layout fails at the join; the relaxed layout accepts one
-- full-block step there, keeps the fixed seam, and still slabs the later drop.
local function relaxed(columns) return assert(shapes.layout(columns,{relaxed=true})) end
local join_columns={{x=-3,y=15,z=0,locked=true,name='mcl_stairs:slab_cobble',param2=0},
    {x=-2,y=15,z=0,locked=true},{x=-1,y=15,z=0,locked=true},{x=0,y=15,z=0,locked=true},
    {x=1,y=14,z=0},{x=2,y=14,z=0},{x=3,y=13,z=0},{x=4,y=13,z=0}}
local strict_join,strict_join_why=shapes.layout(join_columns)
assert(strict_join==nil and strict_join_why=='no compatible layout found')
local join=relaxed(join_columns)
assert(at(join,-3,0).name=='mcl_stairs:slab_cobble' and at(join,-3,0).fixed==true)
assert(at(join,-2,0).name=='mcl_core:cobble' and at(join,0,0).name=='mcl_core:cobble')
assert(at(join,2,0).name=='mcl_stairs:slab_cobble')
assert(at(join,4,0).name=='mcl_core:cobble')
-- The relaxed pair never applies to a fixed slab: a rise beside it still fails.
local slab_rise,slab_rise_why=shapes.layout({{x=0,y=14,z=0,locked=true,name='mcl_stairs:slab_cobble',param2=0},
    {x=1,y=15,z=0}},{relaxed=true})
assert(slab_rise==nil and slab_rise_why=='no compatible layout found')
-- A two-node step beside a locked full block is not a relaxed pair.
local two_step,two_step_why=shapes.layout({{x=0,y=15,z=0,locked=true},{x=1,y=13,z=0}},{relaxed=true})
assert(two_step==nil and two_step_why=='no compatible layout found')
-- Measure every adjacent pair from the shape names, in all four directions.
-- A step between a locked full block and an unlocked column may be two
-- half-nodes at most; every other step (not both locked) may be one.
local heading_of={[1]={1,0},[0]={0,1},[3]={-1,0},[2]={0,-1}}
local function top(e,sx,sz)
    if e.name=='mcl_core:cobble' then return 2*e.y+1 end
    if e.name=='mcl_stairs:slab_cobble' then return 2*e.y end
    local h=heading_of[e.param2]
    return 2*e.y+((sx*h[1]+sz*h[2])>0 and 1 or 0)
end
local function verify_steps(layout,columns)
    local by,locked={},{}
    for _,p in ipairs(layout) do by[p.x..':'..p.z]=p end
    for _,p in ipairs(columns) do locked[p.x..':'..p.z]=p.locked==true end
    local checked=0
    for _,p in ipairs(layout) do
        for _,d in ipairs({{1,0},{0,1},{-1,0},{0,-1}}) do
            local n=by[(p.x+d[1])..':'..(p.z+d[2])]
            local lp,ln=locked[p.x..':'..p.z],locked[(p.x+d[1])..':'..(p.z+d[2])]
            if n and not (lp and ln) then
                local limit=1
                if lp~=ln then
                    local lf=lp and p or n
                    if lf.name=='mcl_core:cobble' then limit=2 end
                end
                for _,s in ipairs({-1,1}) do
                    local ax,az,bx,bz
                    if d[1]~=0 then ax,az,bx,bz=d[1],s,-d[1],s else ax,az,bx,bz=s,d[2],s,-d[2] end
                    local diff=math.abs(top(p,ax,az)-top(n,bx,bz))
                    assert(diff<=limit,('step %d,%d -> %d,%d is %d half-nodes'):format(p.x,p.z,n.x,n.z,diff))
                    checked=checked+1
                end
            end
        end
    end
    return checked
end
-- The one-node descent past a locked full block: the join is a full-block step
-- and the descent continues with a stair facing the locked block, not a slab.
local descent={{x=0,y=15,z=0,locked=true},{x=1,y=14,z=0},{x=2,y=13,z=0},{x=3,y=12,z=0}}
local descended=relaxed(descent)
assert(verify_steps(descended,descent)>0)
assert(at(descended,1,0).name=='mcl_stairs:stair_cobble' and at(descended,1,0).param2==3)
-- A slab beside the locked block would be a 1.5-node step; the layout must avoid it.
assert(at(descended,1,0).name~='mcl_stairs:slab_cobble')
-- A rise past a locked full block is checked by the same edge comparison.
local rising={{x=0,y=14,z=0,locked=true},{x=1,y=15,z=0},{x=2,y=16,z=0},{x=3,y=16,z=0}}
local risen=relaxed(rising)
assert(verify_steps(risen,rising)>0 and at(risen,1,0).y==15)
-- The default call keeps the strict behaviour.
assert(not shapes.layout(join_columns,{relaxed=false}))
print('ok - bounded road shape layout')
