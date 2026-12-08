---Wall-clock milliseconds for span durations.
---
---This is the portable fallback: plain Lua has no sub-second wall clock
---(os.clock is CPU time, which stands still while a span waits on a
---process), so durations are whole seconds. Flavors with a monotonic clock
---replace this module: clock@luajit.lua, clock@luajit@windows.lua.
local M = {}

M.resolution_ms = 1000

---Milliseconds from an arbitrary origin; only differences are meaningful.
---@return integer
function M.now_ms()
  return os.time() * 1000
end

return M
