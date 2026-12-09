---Standard streams for clingy.session.serve on LuaJIT under Windows.
---
---poll(2) does not exist there and WSAPoll only takes sockets, so this uses the
---portable fallback (no poll: cancel reaches queued requests and open prompts).
---Without this file, session_io@luajit.lua would be selected on Windows too.
local M = {}

function M.stdio()
  return io.stdin, nil
end

---Unix domain sockets need the FFI (clingy.session_io@luajit on POSIX).
function M.unix_listen(_)
  error("clingy.session_io: Unix socket sessions need LuaJIT on Linux, macOS or BSD", 2)
end

function M.unix_connect(_)
  error("clingy.session_io: Unix socket sessions need LuaJIT on Linux, macOS or BSD", 2)
end

return M
