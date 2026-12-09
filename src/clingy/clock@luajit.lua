---Wall-clock milliseconds for span durations on LuaJIT (POSIX):
---clock_gettime(CLOCK_MONOTONIC) through the FFI.
local ffi = require("ffi")

pcall(ffi.cdef, "struct clingy_timespec { long tv_sec; long tv_nsec; };")
pcall(ffi.cdef, "int clock_gettime(int clock_id, void *tp);")

-- CLOCK_MONOTONIC differs per system.
local CLOCK_MONOTONIC = ({ OSX = 6, BSD = 4 })[ffi.os] or 1

local M = {}

local ts = ffi.new("struct clingy_timespec[1]")
local ok = pcall(function()
  return ffi.C.clock_gettime(CLOCK_MONOTONIC, ts) == 0
end)

if ok and ffi.C.clock_gettime(CLOCK_MONOTONIC, ts) == 0 then
  M.resolution_ms = 1

  ---Milliseconds from an arbitrary origin; only differences are meaningful.
  ---@return integer
  function M.now_ms()
    ffi.C.clock_gettime(CLOCK_MONOTONIC, ts)
    return math.floor(tonumber(ts[0].tv_sec) * 1000 + tonumber(ts[0].tv_nsec) / 1000000)
  end
else
  M.resolution_ms = 1000
  function M.now_ms()
    return os.time() * 1000
  end
end

return M
