-- A Clingy app served over stdio, for tests/session_pipe.py.
-- Usage: <lua|luajit> tests/fixtures/session_app.lua <env share dir>
local share = arg[1] or "./.moonstone/env/share/lua/5.4"
package.path = "./src/?.lua;./src/?/init.lua;" .. share .. "/?.lua;" .. share .. "/?/init.lua;" .. package.path

-- The checkout's env records its own flavor (lua54); this script also runs
-- under LuaJIT against that env, so select variants for the running
-- interpreter instead. In a real LuaJIT env, moonstone.target already says so.
-- (install is idempotent: Clingy's own install() call below becomes a no-op.)
local target = require("moonstone.target")
require("moonstone.variants").install({
  family = jit and "luajit" or "lua",
  level = jit and 51 or tonumber((_VERSION:gsub("%D", ""))),
  os = target.os,
  arch = target.arch,
})

local c = require("clingy")

local app = c.create({
  name = "session-fixture",
  version = "0.0.0",
  root = c.node({
    -- ~2 s of work in 200 ticks, one event per tick.
    work = c.node({
      c.run(function(ctx)
        for i = 1, 200 do
          ctx:log("info", "tick " .. i)
          local until_t = os.clock() + 0.01
          while os.clock() < until_t do
          end
        end
        return { finished = true }
      end),
    }),
  }),
})

-- Flavor-selected input: pollable on LuaJIT, plain io.stdin elsewhere.
local flavor = require("clingy.session_io")
local _, poll = flavor.stdio()
io.stderr:write("session_io poll: ", poll and "yes" or "no", "\n")
os.exit(require("clingy.session").serve(app))
