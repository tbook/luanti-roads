-- TEMPORARY CI diagnostic: report Lua memory after each top-level suite.
local real = dofile
local depth = 0
function dofile(f, ...)
  depth = depth + 1
  local before = collectgarbage('count')
  local r = {real(f, ...)}
  depth = depth - 1
  if depth == 0 then
    local raw = collectgarbage('count')
    collectgarbage('collect')
    io.stdout:write(('MEM raw=%.0fKB live=%.0fKB (was %.0fKB) clock=%.1f after %s\n'):format(raw, collectgarbage('count'), before, os.clock(), tostring(f)))
    io.stdout:flush()
  end
  return unpack(r)
end
real('tests/run.lua')
