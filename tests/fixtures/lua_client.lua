-- clingy.client over a Unix socket, for clients/python/tests (LuaJIT only).
-- Usage: luajit tests/fixtures/lua_client.lua <share dir> <socket path>
local share = arg[1]
package.path = "./src/?.lua;./src/?/init.lua;" .. share .. "/?.lua;" .. share .. "/?/init.lua;" .. package.path
local target = require("moonstone.target")
require("moonstone.variants").install({ family = "luajit", level = 51, os = target.os, arch = target.arch })

local encode_json = require("clingy.presentation.composer").encode_json
local client = require("clingy.client").connect_unix(arg[2])
local events = {}
local host = {
  handle_event = function(_, event)
    events[#events + 1] = event.type
  end,
  prompt = function(_, request)
    return request.type == "confirm" or "Lua"
  end,
}
local leaf = client:run({ "group", "sub", "leaf", "a" })
local ask = client:run({ "ask" }, { host = host })
local failed = client:run({ "fail-with-data" })
io.write(encode_json({
  transport = client.ready.transport,
  leaf = leaf.result,
  ask = ask.result,
  ask_events = events,
  failed = { status = failed.status, exit_code = failed.exit_code, result = failed.result, diagnostics = failed.diagnostics },
}), "\n")
client:close()
