---Standard streams for clingy.session.serve on LuaJIT under Windows.
---
---poll(2) does not exist there and WSAPoll only takes sockets, so this uses the
---portable fallback (no poll: cancel reaches queued requests and open prompts).
---Without this file, session_io@luajit.lua would be selected on Windows too.
local M = {}

function M.stdio()
  return io.stdin, nil
end

return M
