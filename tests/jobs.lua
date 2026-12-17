-- SPDX-License-Identifier: GPL-3.0-or-later
local lifecycle=dofile("src/jobs.lua")
local voxelibre=dofile("src/voxelibre.lua")
local survey=dofile("src/survey.lua")
local count=0
local function test(name,fn)
    local ok,err=pcall(fn)
    if not ok then error("jobs "..name..": "..tostring(err)) end
    count=count+1
end
local function point(x,y,z) return {x=x,y=y,z=z} end

test("production VoxeLibre bounds permit padded flat-world survey",function()
    local engine={get_mapgen_setting=function(name)
        return name=="mg_name" and "flat" or "5"
    end}
    local vars={chunksize=5,central_chunk_offset_in_nodes=-32,chunk_size_in_nodes=80,
        mapgen_edge_min=-30912,mapgen_edge_max=31007,mg_overworld_min=9,
        mg_overworld_max=31007,mg_realm_barrier_overworld_end_min=-2020,
        mg_realm_barrier_overworld_end_max=-2009}
    local world=assert(voxelibre.world_config(engine,vars))
    assert(world.dimension_bounds.min_y==9 and world.dimension_bounds.max_y==31000)
    assert(world.safe_generation_bounds.min_y==-2008 and world.chunk_origin.y==-32)
    local bounds=assert(survey.plan(point(0,12,0),point(32,12,0),world))
    assert(bounds.requested_bounds.min_y==-36 and bounds.chunk_bounds.min_y==-112)
end)

test("holders share one server slot and refuse a second holder",function()
    local controller=assert(lifecycle.new())
    assert(controller.active==nil and controller:status("alice").state=="idle")
    local none,no_job=controller:cancel("alice"); assert(none==nil and no_job.code=="no_plan")
    local cancelled_by
    local holder={kind="outward",cancel=function(actor) cancelled_by=actor; return true end,
        status=function() return {op_id="op1",stage="surveying"} end}
    assert(not controller:hold({kind="outward"}))
    local token=assert(controller:hold(holder))
    local again,e=controller:hold(holder); assert(not again and e.code=="busy")
    local slot=controller:status("alice").slot
    assert(slot.kind=="outward" and slot.op_id=="op1" and slot.stage=="surveying")
    assert(controller:cancel("bob") and cancelled_by=="bob" and controller.active==token)
    assert(controller:release({})==false and controller.active==token)
    assert(controller:release(token) and not controller.active)
    assert(controller:release(token)==false)
    assert(controller:status("alice").slot==nil)
    assert(controller:hold(holder))
end)

test("a failing holder status does not break slot status",function()
    local controller=assert(lifecycle.new())
    assert(controller:hold({kind="growth",cancel=function() return true end,status=function() error("boom") end}))
    assert(controller:status("alice").slot.kind=="growth")
end)

print("ok - "..count.." job slot tests")
