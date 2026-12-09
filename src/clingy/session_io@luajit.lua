---Session transports on LuaJIT (POSIX).
---
---stdin is read with poll(2) and read(2) through the FFI, so the session can
---check for a `cancel` between a running command's events without blocking.
---Lines are buffered here; io.stdin is not used, so nothing else may read it.
---
---unix_listen serves sessions on a Unix domain socket (clingy.session.serve_unix).
local ffi = require("ffi")

-- Declarations may already exist (other libraries use the same calls):
-- redefinition errors are ignored and arguments are passed as void*.
pcall(ffi.cdef, "struct clingy_pollfd { int fd; short events; short revents; };")
pcall(ffi.cdef, "int poll(void *fds, unsigned long nfds, int timeout);")
pcall(ffi.cdef, "long read(int fd, void *buf, unsigned long count);")

local C = ffi.C
local POLLIN = 1
local CHUNK = 65536
local EINTR = 4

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
    elseif ffi.errno() ~= EINTR then
      eof = true -- a reset connection or a closed descriptor: never spin on it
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

-- ---------------------------------------------------------------------------
-- Unix domain sockets
-- ---------------------------------------------------------------------------

pcall(ffi.cdef, "int socket(int domain, int type, int protocol);")
pcall(ffi.cdef, "int bind(int fd, const void *addr, unsigned int len);")
pcall(ffi.cdef, "int listen(int fd, int backlog);")
pcall(ffi.cdef, "int accept(int fd, void *addr, void *len);")
pcall(ffi.cdef, "int connect(int fd, const void *addr, unsigned int len);")
pcall(ffi.cdef, "long send(int fd, const void *buf, unsigned long len, int flags);")
pcall(ffi.cdef, "int setsockopt(int fd, int level, int name, const void *value, unsigned int len);")
pcall(ffi.cdef, "int close(int fd);")
pcall(ffi.cdef, "int unlink(const char *path);")
pcall(ffi.cdef, "int chmod(const char *path, unsigned int mode);")
pcall(ffi.cdef, "char *strerror(int errnum);")

local BSD_LAYOUT = ffi.os == "OSX" or ffi.os == "BSD"
if BSD_LAYOUT then
  pcall(ffi.cdef, "struct clingy_sockaddr_un { unsigned char sun_len; unsigned char sun_family; char sun_path[104]; };")
else
  pcall(ffi.cdef, "struct clingy_sockaddr_un { unsigned short sun_family; char sun_path[108]; };")
end

local AF_UNIX, SOCK_STREAM = 1, 1
-- Writing to a client that left must fail, not kill the process with SIGPIPE.
local MSG_NOSIGNAL = ffi.os == "Linux" and 0x4000 or 0
local SOL_SOCKET = BSD_LAYOUT and 0xffff or 1
local SO_NOSIGPIPE = 0x1022

local function os_error(what)
  local errno = ffi.errno()
  return string.format("%s: %s", what, ffi.string(C.strerror(errno)))
end

local function address(path)
  local addr = ffi.new("struct clingy_sockaddr_un")
  local limit = ffi.sizeof(addr.sun_path) - 1
  if #path > limit then
    error(string.format("socket path is longer than %d bytes: %s", limit, path), 3)
  end
  addr.sun_family = AF_UNIX
  if BSD_LAYOUT then
    addr.sun_len = ffi.sizeof(addr)
  end
  ffi.copy(addr.sun_path, path)
  return addr
end

---A session transport over a connected stream socket.
---@param fd integer
---@return clingy.SessionTransport
function M.socket_transport(fd)
  if BSD_LAYOUT then
    local one = ffi.new("int[1]", 1)
    C.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, one, ffi.sizeof("int"))
  end
  local input, poll = M.fd_lines(fd)
  local closed = false
  return {
    name = "unix",
    fd = fd,
    read = function()
      return input:read("*l")
    end,
    poll = function()
      return poll()
    end,
    write = function(_, line)
      local data = line .. "\n"
      local sent = 0
      while sent < #data do
        local n = tonumber(C.send(fd, ffi.cast("const char *", data) + sent, #data - sent, MSG_NOSIGNAL))
        if n < 0 then
          if ffi.errno() ~= EINTR then
            error(os_error("send"), 0)
          end
        else
          sent = sent + n
        end
      end
    end,
    close = function()
      if not closed then
        closed = true
        C.close(fd)
      end
    end,
  }
end

---Connect to a session served on `path` (clingy.client.connect_unix).
---@param path string
---@return clingy.SessionTransport
function M.unix_connect(path)
  local addr = address(path)
  local fd = C.socket(AF_UNIX, SOCK_STREAM, 0)
  if fd < 0 then
    error(os_error("socket"), 2)
  end
  if C.connect(fd, addr, ffi.sizeof(addr)) ~= 0 then
    local err = os_error("connect " .. path)
    C.close(fd)
    error(err, 2)
  end
  return M.socket_transport(fd)
end

---Listen on `path` (mode 0600: only this user). A socket file left by a dead
---server is replaced; a live one is an error.
---@param path string
---@return { path: string, accept: fun(self: any): clingy.SessionTransport, close: fun(self: any) }
function M.unix_listen(path)
  local addr = address(path)
  local fd = C.socket(AF_UNIX, SOCK_STREAM, 0)
  if fd < 0 then
    error(os_error("socket"), 2)
  end
  if C.bind(fd, addr, ffi.sizeof(addr)) ~= 0 then
    -- Something is there: a live server (connect works) or a stale file.
    local probe = C.socket(AF_UNIX, SOCK_STREAM, 0)
    local live = probe >= 0 and C.connect(probe, addr, ffi.sizeof(addr)) == 0
    if probe >= 0 then
      C.close(probe)
    end
    if live then
      C.close(fd)
      error("a server is already listening on " .. path, 2)
    end
    C.unlink(path)
    if C.bind(fd, addr, ffi.sizeof(addr)) ~= 0 then
      local err = os_error("bind " .. path)
      C.close(fd)
      error(err, 2)
    end
  end
  C.chmod(path, tonumber("600", 8))
  if C.listen(fd, 16) ~= 0 then
    local err = os_error("listen")
    C.close(fd)
    error(err, 2)
  end
  local listener = { path = path }
  function listener.accept()
    while true do
      local client = C.accept(fd, nil, nil)
      if client >= 0 then
        return M.socket_transport(client)
      end
      if ffi.errno() ~= EINTR then
        error(os_error("accept"), 2)
      end
    end
  end
  function listener.close()
    C.close(fd)
    C.unlink(path)
  end
  return listener
end

return M
