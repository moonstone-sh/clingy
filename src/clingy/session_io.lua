---Standard streams for clingy.session.serve.
---
---This is the portable fallback. Plain Lua cannot test a stream for input
---without blocking, so it returns no `poll`: a `cancel` then reaches queued
---requests and open prompts, but not a command that is already running.
---Flavors with a non-blocking read replace this module (session_io@luajit.lua).
local M = {}

---@return { read: fun(self: any, fmt: string): string? } input
---@return (fun(): string?)? poll
function M.stdio()
  return io.stdin, nil
end

return M
