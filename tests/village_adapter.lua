-- SPDX-License-Identifier: GPL-3.0-or-later
-- Focused contract checks for the optional Living Villages producer adapter.
local adapter=dofile('src/village_adapter.lua')
local function test(name,fn) local ok,e=pcall(fn); if not ok then error('village adapter '..name..': '..tostring(e)) end end
local record={id='v1:0,0,0',revision=1,bell={x=4,y=8,z=4},tower_origin={x=0,y=0,z=0},
    extent={minp={x=-10,y=-20,z=-10},maxp={x=20,y=30,z=20}},buildings={
        {name='belltower',bounds={minp={x=0,y=-20,z=0},maxp={x=8,y=30,z=8}}},
        {name='house',status='pending',bounds={minp={x=12,y=-20,z=12},maxp={x=18,y=20,z=18}}}}}
local api={version=1,get=function(id) if id==record.id then return record end end,
    nearby=function() return {records={record},truncated=false} end}
test('optional absence leaves API unavailable',function()
    local a=adapter.new(function() return nil end)
    local r,e=a:get(record.id); assert(not r and e.code=='village_unavailable')
end)
test('bell-published record stays eligible while a building is pending',function()
    local a=adapter.new(function() return {villages=api} end)
    local got=assert(a:get(record.id)); assert(got.buildings[2].status=='pending')
    local list,info=a:nearby({x=0,y=0,z=0},200,20)
    assert(#list==1 and list[1].id==record.id and info.truncation=='none')
end)
test('malformed and unsupported records are rejected',function()
    local malformed={version=1,get=function() return {id='bad'} end,nearby=function() return {records={},truncated=false} end}
    local a=adapter.new(function() return {villages=malformed} end)
    local got,e=a:get('bad'); assert(not got and e.code=='ineligible_village')
    local b=adapter.new(function() return {villages={version=2,get=api.get,nearby=api.nearby}} end)
    local _,why=b:get(record.id); assert(why.code=='village_unsupported')
end)
test('truncated producer query is surfaced',function()
    local truncated={version=1,get=api.get,nearby=function() return {records={record},truncated=true} end}
    local a=adapter.new(function() return {villages=truncated} end)
    local list,info=a:nearby({x=0,y=0,z=0},100,20); assert(list and info.truncation=='truncated')
end)
print('ok - 4 Living Villages adapter tests')
