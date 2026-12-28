-- SPDX-License-Identifier: GPL-3.0-or-later
-- Towns exits three nodes wide (#241): accepted by the adapter and the
-- connector, for outward starts and growth arrivals, in every direction.
local surface=dofile('src/surface.lua')
local connectors=dofile('src/connectors.lua')
local edges=dofile('src/edges.lua')
assert(edges.set_raster(dofile('src/raster.lua')))
local adapter=dofile('src/towns_adapter.lua')
local fixture=dofile('tests/connector_fixture.lua')
local towns_fixture=dofile('tests/towns_fixture.lua')
local bounds={min_x=-32,max_x=47,min_y=-32,max_y=31,min_z=-32,max_z=47}
local DIRS={{x=1,z=0,p2=1},{x=-1,z=0,p2=3},{x=0,z=1,p2=0},{x=0,z=-1,p2=2}}
local count=0
local function test(name,fn)
    local ok,err=pcall(fn); if not ok then error(name..': '..tostring(err)) end
    count=count+1
end
local function lateral(d,p) return p.x*-d.z+p.z*d.x end
local function along(d,p) return p.x*d.x+p.z*d.z end

test('width 3 exit: the road starts on the exit centreline in every direction',function()
    for _,d in ipairs(DIRS) do
        local access,_,desc,target=fixture.exit(d,'flat',3)
        local terrain=assert(surface.inspect(bounds,'country_roads:outward',access))
        local p,err=connectors.exit_endpoints(terrain,desc,target,access,function() end,surface,edges)
        assert(p,('%d,%d: %s'):format(d.x,d.z,err and err.reason or '?'))
        local c=p.start.connector
        assert(c.width==3 and c.landing and lateral(d,p.start.resolved)==1,'not on the exit centre')
        assert(along(d,p.start.resolved)==desc.length+1)
        -- the connector survives the edge-constraint check the planner applies
        assert(edges.connector_constraints({start=p.start,goal=p.goal}))
    end
end)

test('width 3 exit: a growth road arrives on the exit centreline in every direction',function()
    for _,d in ipairs(DIRS) do
        local access,_,desc=fixture.exit(d,'flat',3)
        desc.footprint={{x1=-3,z1=-3,x2=-2,z2=-2}}
        local terrain=assert(surface.inspect(bounds,'country_roads:growth',access))
        local n=desc.length+9
        local start={x=n*d.x+1*-d.z,y=1,z=n*d.z+1*d.x}
        local a,err=connectors.exit_goal(terrain,desc,start,access,function() end,surface,edges)
        assert(a,('%d,%d: %s'):format(d.x,d.z,err and err.reason or '?'))
        local g=a.goal
        assert(g.connector.width==3 and lateral(d,g.resolved)==1,'not on the exit centre')
        assert(along(d,g.resolved)==desc.length+1)
    end
end)

test('adapter: widths 2 to 4 are accepted, 1 and 5 are rejected',function()
    for width=1,5 do
        for _,d in ipairs(DIRS) do
            local exit=towns_fixture.exit({x=d.x,z=d.z},'flat',width)
            local fake=towns_fixture.new()
            local s=towns_fixture.settlement('auto:3:-2',{exit})
            fake.records[s.id]=s
            local a=adapter.new(function() return fake.api end,function() return 0 end)
            local desc,err=a:exit(assert(a:settlement(s.id)),exit.id)
            if width>=2 and width<=4 then
                assert(desc and desc.offsets.max-desc.offsets.min==width-1,('w%d: %s'):format(width,err and err.reason or '?'))
            else
                assert(not desc and err.code=='unsupported_exit',('w%d'):format(width))
            end
        end
    end
end)
print('ok - '..count..' three-wide exit tests')
