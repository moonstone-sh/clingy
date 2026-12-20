-- The app every protocol client is tested against (clients/rust,
-- clients/python, tests/presentation/protocol_spec.lua). Between them its
-- commands emit every clingy.events.v1 event type and every session message.
--
-- Usage, from the project root:
--   <lua|luajit> tests/fixtures/conformance_app.lua <share dir> stdio
--   <lua|luajit> tests/fixtures/conformance_app.lua <share dir> unix <path> [connections]
--   <lua|luajit> tests/fixtures/conformance_app.lua <share dir> run <argv...>   (one-shot, --json implied)
-- Run as a script (not required by a spec): set up paths and flavors.
local as_script = arg ~= nil and arg[0] ~= nil and arg[0]:match("conformance_app%.lua$") ~= nil

if as_script then
  local share = arg[1] or "./.moonstone/env/share/lua/5.4"
  package.path = "./src/?.lua;./src/?/init.lua;" .. share .. "/?.lua;" .. share .. "/?/init.lua;" .. package.path
  -- As in session_app.lua: pick module flavors for the running interpreter.
  local target = require("moonstone.target")
  require("moonstone.variants").install({
    family = jit and "luajit" or "lua",
    level = jit and 51 or tonumber((_VERSION:gsub("%D", ""))),
    os = target.os,
    arch = target.arch,
  })
end

local c = require("clingy")
local v = require("valua")

local M = {}

local function busy_wait(seconds)
  local until_t = os.clock() + seconds
  while os.clock() < until_t do
  end
end

function M.app()
  return c.create({
    name = "conformance",
    version = "1.0.0",
    root = c.node({
      everything = c.node({
        c.option({ key = "label", aliases = { "--label" }, value = { schema = v.string(), attached = { "=" }, detached = true } }),
        c.run(function(ctx)
          ctx:span("outer", function()
            ctx:span("inner", function()
              ctx:progress("work", 50, "half way")
            end)
          end)
          ctx:milestone("reached")
          ctx:log("info", "with metadata", { answer = 42 })
          -- Control characters must reach the client as valid JSON.
          local proc = ctx:spawn({ argv = { "printf", "\27[1mbold\27[0m\\t\\001" }, mode = "capture" })
          proc:send_ipc({ hello = "child" })
          proc:wait()
          ctx.app:handle_signal("SIGHUP", ctx)
          return { label = ctx.args.label or "none", nested = { list = { 1, 2, 3 } } }
        end),
      }, { description = "Emit one of every event" }),
      ["fail-with-data"] = c.node({
        c.run(function(ctx)
          ctx:fail("verification failed", 3)
          return { diff = { "a", "b" } }
        end),
      }, { description = "Fail with a structured result" }),
      boom = c.node({
        c.run(function()
          error("kaboom", 0)
        end),
      }, { description = "Raise an error" }),
      coded = c.node({
        c.run(function()
          error(c.error("not_found", "no world 'x'", { kind = "world", ref = "x" }, { exit_code = 5 }), 0)
        end),
      }, { description = "Raise a structured error (clingy.error)" }),
      ask = c.node({
        c.run(function(ctx)
          local sure = ctx:confirm("Sure?", { default = false })
          local name = ctx:prompt({ type = "text", prompt = "Name?", default = "anon" })
          return { sure = sure, name = name }
        end),
      }, { description = "Ask two questions" }),
      slow = c.node({
        c.run(function(ctx)
          for i = 1, 200 do
            ctx:log("info", "tick " .. i)
            busy_wait(0.01)
          end
          return { finished = true }
        end),
      }, { description = "About two seconds of cancellable work" }),
      nap = c.node({
        c.run(function(ctx)
          ctx:span("nap", function()
            busy_wait(0.06)
          end)
          return {}
        end),
      }, { description = "A span of about 60 ms" }),
      group = c.node({
        sub = c.node({
          leaf = c.node({
            c.arg({ key = "word", schema = v.picklist({ "a", "b" }) }),
            c.run(function(ctx)
              return { word = ctx.args.word }
            end),
          }, { description = "A nested command" }),
        }),
      }),
    }),
  })
end

if not as_script then
  return M -- required by a spec
end

local mode = arg[2] or "stdio"
local app = M.app()
if mode == "stdio" then
  os.exit(require("clingy.session").serve(app))
elseif mode == "unix" then
  local path = assert(arg[3], "unix needs a socket path")
  os.exit(require("clingy.session").serve_unix(app, path, {
    connections = tonumber(arg[4]),
    on_listen = function(p)
      io.stderr:write("listening on ", p, "\n")
    end,
  }))
elseif mode == "run" then
  local argv = {}
  for i = 3, #arg do
    argv[#argv + 1] = arg[i]
  end
  os.exit(app:run(argv, { composer_mode = "json" }))
else
  error("unknown mode " .. tostring(mode))
end
