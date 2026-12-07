local h = require("tests.harness")
local c = require("clingy")
local v = require("valua")
local session = require("clingy.session")
local events = require("clingy.events")
local alter_jsonc = require("alter_jsonc")

local describe, it = h.describe, h.it
local assert = h.assert

---Lines fed to the session one by one; `on_read(n)` may append more as the run progresses.
---@param lines string[]
---@param on_read? fun(n: integer, lines: string[])
local function input(lines, on_read)
  local reads = 0
  return {
    read = function(_)
      reads = reads + 1
      if on_read then
        on_read(reads, lines)
      end
      return table.remove(lines, 1)
    end,
  }
end

local function output()
  local out = { messages = {} }
  function out:write(...)
    for _, chunk in ipairs({ ... }) do
      for line in tostring(chunk):gmatch("[^\n]+") do
        local doc, err = alter_jsonc.parse(line)
        if not doc then
          error("output line is not JSON (" .. tostring(err and err.message or err) .. "): " .. line)
        end
        table.insert(self.messages, doc:value_at({}))
      end
    end
  end
  return out
end

local function select(out, kind, request_id)
  local found = {}
  for _, m in ipairs(out.messages) do
    if m.type == kind and (request_id == nil or m.request_id == request_id) then
      table.insert(found, m)
    end
  end
  return found
end

local function app()
  return c.create({
    name = "demo",
    version = "1.2.3",
    root = c.node({
      greet = c.node({
        c.arg({ key = "name", schema = v.string() }),
        c.option({ key = "times", aliases = { "--times" }, value = { schema = v.picklist({ "1", "2" }), detached = true } }),
        c.run(function(ctx)
          ctx:span("greeting", function()
            ctx:progress("greet", 50, "half")
          end)
          return { greeting = "hello " .. ctx.args.name }
        end),
      }, { description = "Greet someone" }),
      ask = c.node({
        c.run(function(ctx)
          local sure = ctx:confirm("Sure?", { default = false })
          local name = ctx:prompt({ type = "text", prompt = "Name?", default = "anon" })
          return { sure = sure, name = name }
        end),
      }, { description = "Ask two questions" }),
      loop = c.node({
        c.run(function(ctx)
          for i = 1, 50 do
            ctx:log("info", "tick " .. i)
          end
          return { finished = true }
        end),
      }),
    }),
  })
end

describe("Session protocol (clingy.session.v1)", function()
  it("announces itself with the command graph", function()
    local out = output()
    session.serve(app(), { input = input({}), output = out })
    local ready = out.messages[1]
    assert.equal(ready.type, "session_ready")
    assert.equal(ready.protocol, "clingy.session.v1")
    assert.equal(ready.app_name, "demo")
    assert.equal(ready.version, "1.2.3")
    local greet
    for _, cmd in ipairs(ready.commands) do
      if cmd.path[1] == "greet" then
        greet = cmd
      end
    end
    assert.not_nil(greet, "greet listed")
    assert.equal(greet.description, "Greet someone")
    assert.equal(greet.runnable, true)
    local keys = {}
    for _, d in ipairs(greet.declarations) do
      keys[d.key] = d
    end
    assert.equal(keys.name.kind, "arg")
    assert.same(keys.times.choices, { "1", "2" })
    assert.equal(out.messages[#out.messages].type, "session_closed", "EOF closes the session")
  end)

  it("tags every event of an invocation with its request id and finishes it", function()
    local out = output()
    session.serve(app(), {
      input = input({
        '{"type":"invoke","id":"r1","argv":["greet","ada"]}',
        '{"type":"invoke","id":"r2","argv":["greet","linus"]}',
      }),
      output = out,
    })
    for _, id in ipairs({ "r1", "r2" }) do
      local result = select(out, "result", id)[1]
      assert.not_nil(result, "result for " .. id)
      assert.equal(result.protocol, "clingy.events.v1")
      local finish = select(out, "request_finish", id)[1]
      assert.equal(finish.exit_code, 0)
      assert.equal(finish.status, "ok")
    end
    assert.equal(select(out, "result", "r1")[1].data.greeting, "hello ada")
    assert.equal(#select(out, "progress", "r1"), 1)
    local first = select(out, "invocation_start", "r1")[1].invocation_id
    local second = select(out, "invocation_start", "r2")[1].invocation_id
    assert.not_equal(first, second, "invocation ids are unique within a session")
  end)

  it("round-trips prompts and runs requests queued meanwhile afterwards", function()
    local out = output()
    session.serve(app(), {
      input = input({
        '{"type":"invoke","id":"q","argv":["ask"]}',
        '{"type":"invoke","id":"later","argv":["greet","grace"]}',
        '{"type":"prompt_response","id":"q","prompt_id":"q:1","value":true}',
        '{"type":"prompt_response","id":"q","prompt_id":"q:2","value":"Ada"}',
      }),
      output = out,
    })
    local prompts = select(out, "prompt", "q")
    assert.equal(#prompts, 2)
    assert.equal(prompts[1].prompt_type, "confirm")
    assert.equal(prompts[1].default, false)
    assert.equal(prompts[2].prompt_type, "text")
    local result = select(out, "result", "q")[1]
    assert.equal(result.data.sure, true)
    assert.equal(result.data.name, "Ada")
    local order = {}
    for _, m in ipairs(out.messages) do
      if m.type == "request_finish" then
        table.insert(order, m.request_id)
      end
    end
    assert.same(order, { "q", "later" }, "queued invoke runs after the prompting one")
  end)

  it("uses the prompt default when the client answers null", function()
    local out = output()
    session.serve(app(), {
      input = input({
        '{"type":"invoke","id":"q","argv":["ask"]}',
        '{"type":"prompt_response","id":"q","prompt_id":"q:1","value":null}',
        '{"type":"prompt_response","id":"q","prompt_id":"q:2"}',
      }),
      output = out,
    })
    local result = select(out, "result", "q")[1]
    assert.equal(result.data.sure, false)
    assert.equal(result.data.name, "anon")
  end)

  it("cancels at an open prompt: interrupted, exit 130", function()
    local out = output()
    session.serve(app(), {
      input = input({
        '{"type":"invoke","id":"q","argv":["ask"]}',
        '{"type":"cancel","id":"q"}',
      }),
      output = out,
    })
    local finish = select(out, "request_finish", "q")[1]
    assert.equal(finish.exit_code, 130)
    assert.equal(finish.status, "interrupted")
    assert.equal(select(out, "invocation_finish", "q")[1].status, "interrupted")
    assert.equal(#select(out, "result", "q"), 0)
  end)

  it("cancels a running invocation at its next checkpoint via poll", function()
    local out = output()
    local polls = 0
    session.serve(app(), {
      input = input({ '{"type":"invoke","id":"l","argv":["loop"]}' }),
      output = out,
      poll = function()
        polls = polls + 1
        if polls == 10 then
          return '{"type":"cancel","id":"l"}'
        end
      end,
    })
    local finish = select(out, "request_finish", "l")[1]
    assert.equal(finish.status, "interrupted")
    local ticks = #select(out, "log", "l")
    assert.truthy(ticks < 50, "stopped early, after " .. ticks .. " ticks")
  end)

  it("cancels a queued request without running it", function()
    local out = output()
    session.serve(app(), {
      input = input({
        '{"type":"invoke","id":"q","argv":["ask"]}',
        '{"type":"invoke","id":"queued","argv":["greet","x"]}',
        '{"type":"cancel","id":"queued"}',
        '{"type":"prompt_response","id":"q","prompt_id":"q:1","value":true}',
        '{"type":"prompt_response","id":"q","prompt_id":"q:2","value":"y"}',
      }),
      output = out,
    })
    assert.equal(select(out, "request_finish", "queued")[1].status, "interrupted")
    assert.equal(#select(out, "invocation_start", "queued"), 0, "never started")
    assert.equal(select(out, "request_finish", "q")[1].status, "ok")
  end)

  it("reports bad requests and keeps serving", function()
    local out = output()
    session.serve(app(), {
      input = input({
        "not json",
        '{"type":"invoke","id":"bad","argv":"greet"}',
        '{"type":"teleport","id":"t"}',
        '{"type":"invoke","id":"unknown","argv":["nope"]}',
        '{"type":"cancel","id":"ghost"}',
        '{"type":"invoke","id":"good","argv":["greet","ok"]}',
      }),
      output = out,
    })
    local diagnostics = select(out, "diagnostic")
    assert.truthy(#diagnostics >= 4, "one diagnostic per bad request")
    assert.equal(select(out, "request_finish", "bad")[1].exit_code, 1, "invalid invoke still finishes")
    assert.equal(select(out, "request_finish", "unknown")[1].status, "failed", "unknown command fails")
    assert.equal(select(out, "request_finish", "good")[1].status, "ok", "session kept serving")
  end)

  it("stops on shutdown and finishes what never ran", function()
    local out = output()
    session.serve(app(), {
      input = input({
        '{"type":"invoke","id":"q","argv":["ask"]}',
        '{"type":"invoke","id":"after","argv":["greet","x"]}',
        '{"type":"shutdown"}',
      }),
      output = out,
    })
    assert.equal(select(out, "request_finish", "q")[1].status, "interrupted")
    assert.equal(select(out, "request_finish", "after")[1].status, "interrupted")
    assert.equal(out.messages[#out.messages].type, "session_closed")
  end)

  it("exposes cancellation to handlers through ctx:cancelled()", function()
    local token = { requested = true }
    local seen
    local rec = c.recording_host()
    local a = c.create({
      name = "x",
      root = c.node({
        c.run(function(ctx)
          seen = ctx:cancelled()
          ctx:checkpoint()
          return { reached = true }
        end),
      }),
    })
    assert.equal(a:run({}, { presentation = rec, cancel = token }), 130)
    assert.equal(seen, true)
  end)
end)

describe("Invocation ids (DRAFT: unseeded math.random)", function()
  it("never repeats within a process", function()
    local seen = {}
    for _ = 1, 500 do
      local id = events.new_invocation_id()
      assert.is_nil(seen[id], "duplicate id " .. id)
      seen[id] = true
    end
  end)
end)
