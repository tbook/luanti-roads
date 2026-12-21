-- Data and results live outside the mod, so use the trusted (insecure) io.
local ie=core.request_insecure_environment()
if ie then io=ie.io; loadfile=ie.loadfile; dofile=ie.dofile end
local a=dofile(core.get_worldpath()..'/args.lua')
core.register_node('simhost:x',{}); core.register_alias('mapgen_stone','simhost:x')
local ok,e=xpcall(function() return assert(loadfile(a.sim..'/'..(a.main or 'sim.lua')))(a) end,debug.traceback)
if not ok then local f=io.open(a.out..'.err','w'); f:write(tostring(e)); f:close() end
core.after(0,function() core.request_shutdown() end)
