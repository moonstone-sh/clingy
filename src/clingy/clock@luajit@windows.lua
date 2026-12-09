---Wall-clock milliseconds for span durations on LuaJIT (Windows):
---QueryPerformanceCounter through the FFI.
local ffi = require("ffi")

pcall(ffi.cdef, "int QueryPerformanceCounter(int64_t *count);")
pcall(ffi.cdef, "int QueryPerformanceFrequency(int64_t *frequency);")

local M = {}

local kernel32 = ffi.load("kernel32")
local counter = ffi.new("int64_t[1]")
local frequency = ffi.new("int64_t[1]")

if kernel32.QueryPerformanceFrequency(frequency) ~= 0 and frequency[0] > 0 then
  local per_ms = tonumber(frequency[0]) / 1000
  M.resolution_ms = 1

  ---Milliseconds from an arbitrary origin; only differences are meaningful.
  ---@return integer
  function M.now_ms()
    kernel32.QueryPerformanceCounter(counter)
    return math.floor(tonumber(counter[0]) / per_ms)
  end
else
  M.resolution_ms = 1000
  function M.now_ms()
    return os.time() * 1000
  end
end

return M
