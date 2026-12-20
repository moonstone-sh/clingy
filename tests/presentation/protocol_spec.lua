-- clingy.protocol is the single declaration of both wire protocols: what
-- Clingy emits must match it exactly (strict: no undeclared field), and the
-- engine fixes that froze the protocol (MS-21, MS-25..28) hold.
local h = require("tests.harness")
local c = require("clingy")
local session = require("clingy.session")
local protocol = require("clingy.protocol")
local alter_jsonc = require("alter_jsonc")
local encode_json = require("clingy.presentation.composer").encode_json
local fixture = require("tests.fixtures.conformance_app")

local describe, it = h.describe, h.it
local assert = h.assert

local function decode(line)
  local doc, err = alter_jsonc.parse(line)
  if not doc then
    error("not JSON (" .. tostring(err and err.message or err) .. "): " .. line)
  end
  return doc:value_at({})
end

---An in-memory transport: requests from `lines`, messages decoded into `out`.
local function memory_transport(lines, name)
  local out = {}
  return {
    name = name or "memory",
    read = function()
      return table.remove(lines, 1)
    end,
    write = function(_, line)
      assert.falsy(line:find("\n", 1, true), "one message per line")
      out[#out + 1] = decode(line)
    end,
  }, out
end

local function serve(lines)
  local transport, out = memory_transport(lines)
  session.serve(fixture.app(), { transport = transport })
  return out
end

local function of(out, kind, request_id)
  local found = {}
  for _, m in ipairs(out) do
    if m.type == kind and (request_id == nil or m.request_id == request_id) then
      found[#found + 1] = m
    end
  end
  return found
end

local function invoke(id, argv)
  return encode_json({ type = "invoke", id = id, argv = argv })
end

describe("Protocol declarations (clingy.protocol)", function()
  it("matches everything Clingy emits, strictly", function()
    local out = serve({
      invoke("e", { "everything", "--label=x" }),
      invoke("f", { "fail-with-data" }),
      invoke("b", { "boom" }),
      invoke("c", { "coded" }),
      invoke("p", { "--nope" }),
      invoke("g", { "group", "sub", "leaf", "a" }),
      invoke("q", { "ask" }),
      '{"type":"prompt_response","id":"q","prompt_id":"q:1","value":true}',
      '{"type":"prompt_response","id":"q","prompt_id":"q:2"}',
      '{"type":"cancel","id":"nobody"}',
    })
    local seen = {}
    for _, m in ipairs(out) do
      local ok, err = protocol.validate(m, { strict = true })
      assert.truthy(ok, tostring(err))
      seen[m.protocol .. " " .. m.type] = true
    end
    for _, msg in ipairs(protocol.events) do
      assert.truthy(seen[protocol.EVENTS .. " " .. msg.type], "emitted: " .. msg.type)
    end
    for _, msg in ipairs(protocol.session_messages) do
      assert.truthy(seen[protocol.SESSION .. " " .. msg.type], "emitted: " .. msg.type)
    end
  end)

  it("rejects what a reader must not accept", function()
    local base = { protocol = protocol.EVENTS, type = "log", invocation_id = "i", sequence = 1, timestamp = 1, level = "info", message = "x" }
    assert.truthy(protocol.validate(base))
    local copy = {}
    for k, v in pairs(base) do
      copy[k] = v
    end
    copy.sequence = 0
    assert.falsy(protocol.validate(copy))
    copy.sequence, copy.message = 1, nil
    assert.falsy(protocol.validate(copy))
    -- Unknown fields: fine for readers, refused in strict mode.
    copy.message, copy.extra = "x", true
    assert.truthy(protocol.validate(copy))
    assert.falsy(protocol.validate(copy, { strict = true }))
    assert.falsy(protocol.validate({ protocol = protocol.EVENTS, type = "teleport" }))
  end)

  it("keeps the session's request schemas in clingy.protocol", function()
    for _, request in ipairs(protocol.requests) do
      assert.equal(session.request_schemas[request.type], request.schema)
    end
  end)
end)

describe("Protocol fixes", function()
  it("an invocation whose argv does not parse still starts and finishes (clean message)", function()
    local out = serve({ invoke("p", { "--nope" }) })
    local kinds = {}
    for _, m in ipairs(out) do
      if m.request_id == "p" then
        kinds[#kinds + 1] = m.type
      end
    end
    assert.same(kinds, { "invocation_start", "diagnostic", "invocation_finish", "request_finish" })
    assert.equal(of(out, "diagnostic", "p")[1].message, "Unknown option or flag '--nope' for command 'root'")
    assert.is_nil(of(out, "invocation_start", "p")[1].command_path)
  end)

  it("command_path is the full route (DRAFT-24 / MS-28)", function()
    local out = serve({ invoke("g", { "group", "sub", "leaf", "a" }), invoke("r", { "everything" }) })
    local start = of(out, "invocation_start", "g")[1]
    assert.equal(start.target_command, "leaf")
    assert.same(start.command_path, { "group", "sub", "leaf" })
    assert.same(of(out, "invocation_start", "r")[1].command_path, { "everything" })
  end)

  it("a failed command's returned value is its result (DRAFT-19 / MS-26)", function()
    local out = serve({ invoke("f", { "fail-with-data" }) })
    local results = of(out, "result", "f")
    assert.equal(#results, 1)
    assert.same(results[1].data, { diff = { "a", "b" } })
    assert.equal(of(out, "request_finish", "f")[1].exit_code, 3)
  end)

  it("a failing command that emitted its result is not emitted twice", function()
    local app = c.create({
      name = "twice",
      root = c.node({
        c.run(function(ctx)
          ctx:result({ early = true })
          ctx:fail("no", 2)
          return { late = true }
        end),
      }),
    })
    local events = {}
    local host = { handle_event = function(_, e) events[#events + 1] = e end }
    assert.equal(app:run({}, { presentation = host }), 2)
    local results = {}
    for _, e in ipairs(events) do
      if e.type == "result" then
        results[#results + 1] = e.data
      end
    end
    assert.same(results, { { early = true } })
  end)

  it("span durations come from clingy.clock (DRAFT-16 / MS-25)", function()
    local clock = require("clingy.clock")
    local a = clock.now_ms()
    local b = clock.now_ms()
    assert.truthy(math.type == nil or math.type(a) == "integer", "integer milliseconds")
    assert.truthy(b >= a, "monotonic")
    assert.truthy(clock.resolution_ms == 1 or clock.resolution_ms == 1000)
    local out = serve({ invoke("n", { "nap" }) })
    local span_end = of(out, "span_end", "n")[1]
    assert.equal(span_end.duration_ms % clock.resolution_ms, 0)
  end)

  it("presentation host failures are reported once, off stdout (DRAFT-23 / MS-27)", function()
    local app = c.create({
      name = "host",
      root = c.node({
        c.run(function(ctx)
          ctx:log("info", "a")
          ctx:log("info", "b")
        end),
      }),
    })
    local broken = {
      handle_event = function()
        error("renderer bug", 0)
      end,
    }
    local stderr = { text = "" }
    function stderr:write(...)
      self.text = self.text .. table.concat({ ... })
    end
    local stdout = { text = "" }
    function stdout:write(...)
      self.text = self.text .. table.concat({ ... })
    end
    assert.equal(app:run({}, { presentation = broken, stderr = stderr, stdout = stdout }), 0, "containment kept")
    local _, reports = stderr.text:gsub("presentation host failed", "")
    assert.equal(reports, 1, stderr.text)
    assert.matches(stderr.text, "renderer bug")
    assert.equal(stdout.text, "")

    local calls = {}
    app:run({}, {
      presentation = broken,
      stderr = stderr,
      on_host_error = function(err, phase, count)
        calls[#calls + 1] = { err = err, phase = phase, count = count }
      end,
    })
    assert.truthy(#calls >= 4, "every failure reaches the hook")
    assert.equal(calls[1].phase, "handle_event")
    assert.equal(calls[#calls].count, #calls)
  end)

  it("the encoder escapes every control character and prints integral numbers as integers", function()
    local line = encode_json({ s = "\27[1m\1\127\t", n = 3.0, f = 2.5 })
    local value = decode(line)
    assert.equal(value.s, "\27[1m\1\127\t")
    assert.matches(line, '"n":3[,}]')
    assert.equal(value.f, 2.5)
  end)
end)

describe("Session layer (engine / session / transport)", function()
  it("serves over any transport and names it in session_ready", function()
    local transport, out = memory_transport({ invoke("g", { "group", "sub", "leaf", "b" }) }, "test-transport")
    session.serve(fixture.app(), { transport = transport })
    assert.equal(out[1].type, "session_ready")
    assert.equal(out[1].transport, "test-transport")
    assert.same(of(out, "result", "g")[1].data, { word = "b" })
    assert.equal(out[#out].type, "session_closed")
  end)

  it("can be driven step by step by a host with its own loop", function()
    local transport, out = memory_transport({})
    local s = session.new(fixture.app(), transport)
    s:start()
    s:accept(invoke("a", { "group", "sub", "leaf", "a" }))
    s:accept(invoke("b", { "group", "sub", "leaf", "b" }))
    assert.equal(#of(out, "request_finish"), 0, "nothing runs until step")
    assert.truthy(s:step())
    assert.truthy(s:step())
    assert.falsy(s:step(), "queue drained")
    s:close()
    local order = {}
    for _, m in ipairs(of(out, "request_finish")) do
      order[#order + 1] = m.request_id
    end
    assert.same(order, { "a", "b" })
    assert.equal(out[#out].type, "session_closed")
  end)

  it("stops cleanly when the client can no longer be written to", function()
    local writes = 0
    local lines = { invoke("s", { "slow" }), invoke("later", { "group", "sub", "leaf", "a" }) }
    local transport = {
      name = "flaky",
      read = function()
        return table.remove(lines, 1)
      end,
      poll = function()
        return nil
      end,
      write = function()
        writes = writes + 1
        if writes > 3 then
          error("broken pipe")
        end
      end,
    }
    local s = session.new(fixture.app(), transport)
    s:loop()
    assert.truthy(s.gone)
    assert.truthy(writes < 10, "the running command stopped at its next checkpoint (" .. writes .. " writes)")
  end)

  it("passes run_options to every invocation", function()
    local seen = {}
    local transport = memory_transport({ invoke("b", { "boom" }) })
    session.serve(fixture.app(), {
      transport = transport,
      run_options = {
        invocation_id = nil,
        on_host_error = function(err)
          seen[#seen + 1] = err
        end,
      },
    })
    assert.equal(#seen, 0, "no host failure in a healthy session")
  end)
end)

describe("Lua client (clingy.client)", function()
  -- The client reads a recorded session: what serve() wrote for these requests.
  local function recorded(lines)
    local transport, _ = memory_transport(lines)
    local raw = {}
    local write = transport.write
    transport.write = function(t, line)
      raw[#raw + 1] = line
      write(t, line)
    end
    session.serve(fixture.app(), { transport = transport })
    local sent = {}
    local conn = {
      read = function()
        return table.remove(raw, 1)
      end,
      write = function(_, line)
        sent[#sent + 1] = decode(line)
      end,
    }
    return require("clingy.client").new(conn), sent
  end

  it("collects outcomes per request, out of order, with both kinds of diagnostic", function()
    local client = recorded({
      invoke("r1", { "group", "sub", "leaf", "a" }),
      invoke("r2", { "fail-with-data" }),
      '{"type":"invoke","id":"r3"}',
    })
    assert.equal(client.ready.app_name, "conformance")
    local failed = client:wait("r2")
    assert.equal(failed.exit_code, 3)
    assert.same(failed.result, { diff = { "a", "b" } })
    assert.same(failed.diagnostics, { "verification failed" })
    assert.same(client:wait("r1").result, { word = "a" })
    local invalid = client:wait("r3")
    assert.equal(invalid.status, "failed")
    assert.matches(invalid.diagnostics[1], "argv")
  end)

  it("replays events into a presentation host and lets it answer prompts", function()
    local client, sent = recorded({
      invoke("q", { "ask" }),
      '{"type":"prompt_response","id":"q","prompt_id":"q:1","value":true}',
      '{"type":"prompt_response","id":"q","prompt_id":"q:2","value":"Ada"}',
    })
    local seen, started, finished = {}, false, nil
    local host = {
      start = function()
        started = true
      end,
      handle_event = function(_, e)
        seen[#seen + 1] = e.type
      end,
      finish = function(_, r)
        finished = r.status
      end,
      prompt = function(_, request)
        return request.type == "confirm" and true or "Ada"
      end,
    }
    local out = client:wait("q", { host = host })
    assert.same(out.result, { sure = true, name = "Ada" })
    assert.truthy(started)
    assert.equal(finished, "ok")
    assert.equal(seen[1], "invocation_start")
    assert.equal(#sent, 2, "both prompts answered")
    assert.equal(sent[1].type, "prompt_response")
    assert.equal(sent[1].value, true)
  end)
end)
