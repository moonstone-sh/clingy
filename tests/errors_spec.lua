-- Structured errors and extra fields (docs/ERRORS.md): clingy.error, the
-- table forms of the context's emitters, reserved fields.
local h = require("tests.harness")
local c = require("clingy")
local events = require("clingy.events")
local protocol = require("clingy.protocol")
local alter_jsonc = require("alter_jsonc")

local describe, it = h.describe, h.it
local assert = h.assert

local function decode(line)
  local doc = _G.assert(alter_jsonc.parse(line))
  return doc:value_at({})
end

---Runs a one-command app with --json; returns its exit code and events.
local function run(handler)
  local comp = c.composer({ mode = "json", capture = true })
  local app = c.create({ name = "t", presentation = comp, root = c.node({ c.run(handler) }) })
  local code = app:run({})
  local out = {}
  for _, line in ipairs(comp.captured_lines) do
    for l in line:gmatch("[^\n]+") do
      out[#out + 1] = decode(l)
    end
  end
  return code, out
end

local function of(out, kind)
  local found = {}
  for _, e in ipairs(out) do
    if e.type == kind then
      found[#found + 1] = e
    end
  end
  return found
end

describe("clingy.error", function()
  it("is a structured error that still reads as its message", function()
    local e = c.error("not_found", "no world 'x'", { kind = "world" }, { exit_code = 5 })
    assert.truthy(c.is_error(e))
    assert.equal(e.code, "not_found")
    assert.equal(e.args.kind, "world")
    assert.equal(e.exit_code, 5)
    assert.equal(tostring(e), "no world 'x'")
    assert.equal("error: " .. e, "error: no world 'x'")
    assert.equal(e:match("world '(%w)'"), "x")
    assert.falsy(c.is_error({ code = "x", message = "y" }), "only what clingy.error made")
    assert.falsy(c.is_error("text"))
  end)

  it("refuses a code that is not snake_case", function()
    for _, bad in ipairs({ "NotFound", "not-found", "", "9lives", 3 }) do
      assert.falsy(pcall(c.error, bad, "m"), tostring(bad))
    end
    assert.falsy(pcall(c.error, "ok", nil), "a message is required")
    assert.falsy(pcall(c.error, "ok", "m", "args"), "args is a table")
  end)

  it("raised: its code, args and exit code reach the diagnostic, which validates", function()
    local code, out = run(function()
      error(c.error("busy", "busy now", { n = 2 }, { exit_code = 6, extra = { retry_after = 3 } }), 0)
    end)
    assert.equal(code, 6)
    local d = of(out, "diagnostic")[1]
    assert.equal(d.message, "busy now")
    assert.equal(d.code, "busy")
    assert.equal(d.args.n, 2)
    assert.equal(d.exit_code, 6)
    assert.equal(d.retry_after, 3, "opts.extra")
    assert.truthy(protocol.validate(d), "readers accept it")
    assert.equal(of(out, "invocation_finish")[1].exit_code, 6)
  end)

  it("ctx:fail(err, exit): the given exit code wins; empty args are left out", function()
    local code, out = run(function(ctx)
      ctx:fail(c.error("declined", "kept it", {}), 4)
    end)
    assert.equal(code, 4)
    local d = of(out, "diagnostic")[1]
    assert.equal(d.code, "declined")
    assert.equal(d.args, nil)
    local ok, err = protocol.validate(d, { strict = true })
    assert.truthy(ok, tostring(err))
  end)

  it("Clingy codes its own failures", function()
    local comp = c.composer({ mode = "json", capture = true })
    local app = c.create({ name = "t", presentation = comp, root = c.node({ c.run(function() end) }) })
    app:run({ "--nope" })
    local found
    for _, line in ipairs(comp.captured_lines) do
      found = found or line:find('"code":"invalid_args"', 1, true)
    end
    assert.truthy(found, "a command line that doesn't parse")
    local _, out = run(function(ctx)
      error(require("clingy.context").cancellation("stop"), 0)
    end)
    assert.equal(of(out, "diagnostic")[1].code, "cancelled")
  end)
end)

describe("Errors that are not clingy.error", function()
  it("a plain table: its message, not 'table: 0x...', and none of its fields", function()
    local code, out = run(function()
      error({ message = "disk on fire", code = "nope", secret = "s" }, 0)
    end)
    assert.equal(code, 1)
    local d = of(out, "diagnostic")[1]
    assert.equal(d.message, "disk on fire")
    assert.equal(d.code, nil, "only marked errors contribute fields")
    assert.equal(d.secret, nil)
  end)

  it("an object with __tostring, and one with neither", function()
    local obj = setmetatable({ secret = 1 }, { __tostring = function() return "as text" end })
    local _, out = run(function()
      error(obj, 0)
    end)
    assert.equal(of(out, "diagnostic")[1].message, "as text")
    assert.equal(of(out, "diagnostic")[1].secret, nil)
    local _, out2 = run(function()
      error({}, 0)
    end)
    assert.truthy(of(out2, "diagnostic")[1].message:match("^table"), "tostring as the last resort")
  end)

  it("ctx:fail of an object with a message field and a metatable: the text only", function()
    local obj = setmetatable({ message = "from the field", other = 1 }, {})
    local _, out = run(function(ctx)
      ctx:fail(obj)
    end)
    local d = of(out, "diagnostic")[1]
    assert.equal(d.message, "from the field")
    assert.equal(d.other, nil)
  end)
end)

describe("The table forms and extra fields", function()
  it("every emitter takes one table; unknown keys are extra fields", function()
    local code, out = run(function(ctx)
      ctx:progress({ task = "t", percent = 10, message = "step", file = "a.jar" })
      ctx:milestone({ message = "half", stage = 2 })
      ctx:log({ level = "warn", message = "careful", metadata = { a = 1 }, source = "net" })
      ctx:result({ ok = true }, { message = "done", plan = { 1, 2 } })
      ctx:fail({ message = "no world 'x'", code = "not_found", args = { ref = "x" }, exit_code = 5, hint = "list" })
    end)
    assert.equal(code, 5)
    local p = of(out, "progress")[1]
    assert.equal(p.task, "t")
    assert.equal(p.percentage, 10)
    assert.equal(p.file, "a.jar")
    assert.equal(of(out, "milestone")[1].stage, 2)
    local l = of(out, "log")[1]
    assert.equal(l.level, "warn")
    assert.equal(l.metadata.a, 1)
    assert.equal(l.source, "net")
    local r = of(out, "result")[1]
    assert.equal(r.data.ok, true)
    assert.equal(r.message, "done")
    assert.equal(r.plan[2], 2)
    local d = of(out, "diagnostic")[1]
    assert.equal(d.code, "not_found")
    assert.equal(d.args.ref, "x")
    assert.equal(d.hint, "list")
    for _, e in ipairs(out) do
      assert.truthy(protocol.validate(e), e.type)
    end
  end)

  it("the positional forms are unchanged", function()
    local code, out = run(function(ctx)
      ctx:progress("t", 50, "half")
      ctx:log("info", "hi", { k = 1 })
      ctx:result({ data = 1 }, "ok")
      ctx:fail("nope", 3)
    end)
    assert.equal(code, 3)
    assert.equal(of(out, "progress")[1].percentage, 50)
    assert.equal(of(out, "log")[1].metadata.k, 1)
    assert.equal(of(out, "result")[1].data.data, 1, "a table result is data, never the table form")
    assert.equal(of(out, "diagnostic")[1].message, "nope")
    for _, e in ipairs(out) do
      local ok, err = protocol.validate(e, { strict = true })
      assert.truthy(ok, tostring(err))
    end
  end)

  it("an extra field naming a reserved one: the event keeps its value (error / warn / ignore)", function()
    -- The runner raises (events.collisions = "error").
    local code, out = run(function(ctx)
      ctx:progress({ message = "m", sequence = 99 })
    end)
    assert.equal(code, 1)
    assert.truthy(of(out, "diagnostic")[1].message:find("reserved field", 1, true))

    local saved = events.collisions
    events.collisions = "warn"
    local _, warned = run(function(ctx)
      ctx:milestone({ message = "m", type = "x" })
      ctx:milestone({ message = "m", type = "x" })
    end)
    events.collisions = "ignore"
    local _, quiet = run(function(ctx)
      ctx:result(1, { message = "m", protocol = "x" })
    end)
    events.collisions = saved
    local logs = of(warned, "log")
    assert.equal(#logs, 1, "warned once")
    assert.equal(logs[1].level, "warn")
    assert.equal(#of(warned, "milestone"), 2, "the event keeps its type")
    assert.equal(of(quiet, "result")[1].protocol, "clingy.events.v1")
  end)

  it("the reserved lists agree with clingy.protocol", function()
    local env = {}
    for _, f in ipairs(protocol.event_envelope) do
      env[f.name] = true
    end
    env.protocol, env.type = true, true
    for _, k in ipairs(events.ENVELOPE) do
      assert.truthy(env[k], "envelope: " .. k)
      env[k] = nil
    end
    assert.equal(next(env), nil, "envelope field missing from events.ENVELOPE")
    for _, msg in ipairs(protocol.events) do
      local listed = events.FIELDS[msg.type]
      if listed then
        local set = {}
        for _, k in ipairs(listed) do
          set[k] = true
        end
        for _, f in ipairs(msg.fields) do
          assert.truthy(set[f.name], msg.type .. "." .. f.name)
        end
        assert.equal(#listed, #msg.fields, msg.type)
      end
    end
  end)
end)
