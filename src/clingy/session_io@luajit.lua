---Standard streams for clingy.session.serve on LuaJIT (POSIX).
---
---stdin is read with poll(2) and read(2) through the FFI, so the session can
---check for a `cancel` between a running command's events without blocking.
---Lines are buffered here; io.stdin is not used, so nothing else may read it.
local ffi = require("ffi")

-- Declarations may already exist (other libraries use the same calls):
-- redefinition errors are ignored and arguments are passed as void*.
pcall(ffi.cdef, "struct clingy_pollfd { int fd; short events; short revents; };")
pcall(ffi.cdef, "int poll(void *fds, unsigned long nfds, int timeout);")
pcall(ffi.cdef, "long read(int fd, void *buf, unsigned long count);")

local C = ffi.C
local POLLIN = 1
local CHUNK = 65536

local M = {}

---A line reader over a file descriptor, plus a non-blocking poll for one line.
---@param fd? integer default 0
---@return { read: fun(self: any, fmt: string): string? } input
---@return fun(): string? poll
function M.fd_lines(fd)
  fd = fd or 0
  local pfd = ffi.new("struct clingy_pollfd[1]")
  local chunk = ffi.new("char[?]", CHUNK)
  local buffer, eof = "", false

  -- Waits up to timeout_ms (-1: forever) for input, then appends what is there.
  local function fill(timeout_ms)
    if eof then
      return
    end
    pfd[0].fd, pfd[0].events, pfd[0].revents = fd, POLLIN, 0
    local ready = C.poll(ffi.cast("void *", pfd), 1, timeout_ms)
    if ready <= 0 then
      return -- timeout, or EINTR: the caller retries
    end
    local n = tonumber(C.read(fd, chunk, CHUNK))
    if n > 0 then
      buffer = buffer .. ffi.string(chunk, n)
    elseif n == 0 then
      eof = true -- also reached on POLLHUP
    end
  end

  local function take_line()
    local newline = buffer:find("\n", 1, true)
    if newline then
      local line = buffer:sub(1, newline - 1):gsub("\r$", "")
      buffer = buffer:sub(newline + 1)
      return line
    end
  end

  local input = {
    read = function(_)
      while true do
        local line = take_line()
        if line then
          return line
        end
        if eof then
          if buffer ~= "" then -- a last line without a newline still counts
            line, buffer = buffer, ""
            return line
          end
          return nil
        end
        fill(-1)
      end
    end,
  }

  local function poll()
    local line = take_line()
    if line then
      return line
    end
    fill(0)
    return take_line()
  end

  return input, poll
end

function M.stdio()
  return M.fd_lines(0)
end

return M
