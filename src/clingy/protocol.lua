---The wire protocols, declared once: clingy.events.v1 (what an invocation
---emits) and clingy.session.v1 (what a session sends and accepts).
---
---Every message is a Valua schema built from the ordered field lists below.
---Everything else is derived from them: the JSON Schema files in schemas/,
---docs/PROTOCOL_REFERENCE.md and the generated types of the Rust and Python
---clients (scripts/protocol.lua writes them; `--check` fails when one is
---stale). Change a message here, then run `moon run scripts/protocol.lua`.
---
---Compatibility rules (see docs/PROTOCOL_REFERENCE.md):
--- * Readers ignore fields they do not know, and message types they do not
---   know. A v1 protocol only ever gains optional fields and new types.
--- * `protocol` + `type` identify a message. Both protocols have a
---   `diagnostic`, so `type` alone is not enough.
local v = require("valua")

local M = {}

M.EVENTS = "clingy.events.v1"
M.SESSION = "clingy.session.v1"

-- ---------------------------------------------------------------------------
-- Shared types. A `title` names the type in generated code.
-- ---------------------------------------------------------------------------

local function named(schema, title, description)
  return v.annotate(schema, { title = title, description = description })
end

-- A fresh schema per use: a shared node would become a $defs reference.
local function Id()
  return v.pipe(v.string(), v.non_empty())
end

M.types = {}

M.types.Status = named(
  v.picklist({ "ok", "failed", "interrupted" }),
  "Status",
  "How an invocation ended: `ok` (exit 0), `failed` (any other code), `interrupted` (cancelled, exit 130)."
)

M.types.SpanStatus = named(
  v.picklist({ "ok", "error", "interrupted" }),
  "SpanStatus",
  "How a span ended: `ok`, `error` (its function raised), `interrupted` (cancelled, or still open when the invocation unwound)."
)

M.types.LogLevel = named(
  v.picklist({ "debug", "info", "warn", "error", "fatal" }),
  "LogLevel",
  "Severity. Handlers choose it (`ctx:log(level, ...)`), so a reader should accept other strings too."
)

M.types.Stream = named(v.picklist({ "stdout", "stderr" }), "Stream", "Which output stream of a managed process.")

M.types.PromptType = named(
  v.picklist({ "confirm", "text" }),
  "PromptType",
  "`confirm` expects a boolean answer, `text` a string."
)

M.types.Declaration = named(
  v.loose_object({
    key = v.describe(v.string(), "Result key (`ctx.args[key]`)."),
    kind = v.describe(v.string(), "`arg`, `option` or `flag`."),
    names = v.optional(v.describe(v.array(v.string()), "Aliases that reach it (`-o`, `--output`); absent for positionals.")),
    required = v.describe(v.boolean(), "Whether it must occur at least once."),
    multiple = v.describe(v.boolean(), "Whether it may repeat (its value is then an array)."),
    type = v.optional(v.describe(v.string(), "Valua type of its value (`string`, `integer`, `picklist`, ...), when known.")),
    choices = v.optional(v.describe(v.array(v.unknown()), "Allowed values, for a picklist.")),
  }),
  "Declaration",
  "One argument, option or flag of a command."
)

M.types.Command = named(
  v.loose_object({
    path = v.describe(v.array(v.string()), "The words from the root to this command; empty for the root."),
    description = v.optional(v.describe(v.string(), "Its description, when it has one.")),
    runnable = v.describe(v.boolean(), "Whether it has a handler (a group without one only routes)."),
    declarations = v.describe(v.array(M.types.Declaration), "Its own arguments, options and flags."),
  }),
  "Command",
  "One node of the command graph."
)

-- ---------------------------------------------------------------------------
-- Message declarations
-- ---------------------------------------------------------------------------

---@class clingy.protocol.Field
---@field name string
---@field schema table Valua schema of the value
---@field doc string
---@field optional boolean

---@class clingy.protocol.Message
---@field protocol? string nil for session requests
---@field type string
---@field title string generated type name
---@field doc string
---@field fields clingy.protocol.Field[] payload fields, in documentation order
---@field envelope clingy.protocol.Field[] fields every message of its kind carries
---@field schema table loose Valua schema (unknown fields allowed): what readers accept
---@field strict table strict Valua schema: what Clingy itself emits (tests)

local function field(name, schema, doc, optional)
  return { name = name, schema = schema, doc = doc, optional = optional == "optional" }
end

local function pascal(name)
  return (name:gsub("^%l", string.upper):gsub("_(%l)", string.upper))
end

---@param fields clingy.protocol.Field[]
---@param ctor function v.loose_object, v.strict_object or v.object
local function object(fields, ctor, extra)
  local entries = {}
  for _, list in ipairs(extra) do
    for _, f in ipairs(list) do
      local schema = v.describe(f.schema, f.doc)
      entries[f.name] = f.optional and v.optional(schema) or schema
    end
  end
  for _, f in ipairs(fields) do
    local schema = v.describe(f.schema, f.doc)
    entries[f.name] = f.optional and v.optional(schema) or schema
  end
  return ctor(entries)
end

---@return clingy.protocol.Message
local function message(protocol, envelope, spec, loose_ctor, strict_ctor)
  local discriminators = {}
  if protocol then
    discriminators[#discriminators + 1] = field("protocol", v.literal(protocol), "Always `" .. protocol .. "`.")
  end
  discriminators[#discriminators + 1] = field("type", v.literal(spec.type), "Always `" .. spec.type .. "`.")
  local msg = {
    protocol = protocol,
    type = spec.type,
    title = spec.title or pascal(spec.type),
    doc = spec.doc,
    fields = spec.fields or {},
    envelope = envelope,
  }
  msg.schema = v.annotate(object(msg.fields, loose_ctor, { discriminators, envelope }), {
    title = msg.title,
    description = msg.doc,
  })
  msg.strict = object(msg.fields, strict_ctor, { discriminators, envelope })
  return msg
end

-- ---------------------------------------------------------------------------
-- clingy.events.v1
-- ---------------------------------------------------------------------------

M.event_envelope = {
  field("invocation_id", v.string(), "Unique id of the invocation (unique across processes, and within one session)."),
  field("sequence", v.pipe(v.integer(), v.min_value(1)), "1, 2, 3, ... per invocation: strictly increasing by one."),
  field("timestamp", v.integer(), "Unix time in seconds when the event was emitted."),
  field("span_id", v.string(), "The innermost open span, if any.", "optional"),
  field("parent_span_id", v.string(), "That span's parent, for span events of nested spans.", "optional"),
  field("process_id", v.string(), "The managed process the event is about (process_* events).", "optional"),
  field("request_id", Id(), "Session mode only: the `invoke` request that started the invocation.", "optional"),
}

local event_specs = {
  {
    type = "invocation_start",
    doc = "The invocation began. First event of every invocation, even when its argv does not parse.",
    fields = {
      field("app_name", v.string(), "The app's name.", "optional"),
      field("version", v.string(), "The app's version.", "optional"),
      field("target_command", v.string(), "Name of the command that runs (its last word; the root's name for the root). Absent when argv did not parse.", "optional"),
      field("command_path", v.array(v.string()), "The words from the root to that command (`[\"instance\", \"remove\"]`; empty for the root). Absent when argv did not parse.", "optional"),
    },
  },
  {
    type = "invocation_finish",
    doc = "The invocation ended. Last event of every invocation.",
    fields = {
      field("exit_code", v.integer(), "Process exit code: 0 on success, 130 when interrupted."),
      field("status", M.types.Status, "How it ended."),
    },
  },
  {
    type = "span_start",
    doc = "A span (`ctx:span(name, fn)`) opened. `span_id` names it; `parent_span_id` is the enclosing span.",
    fields = { field("name", v.string(), "Span name.") },
  },
  {
    type = "span_end",
    doc = "A span closed. Spans still open when an invocation unwinds end as `interrupted`.",
    fields = {
      field("name", v.string(), "Span name."),
      field("status", M.types.SpanStatus, "How it ended."),
      field("duration_ms", v.pipe(v.integer(), v.min_value(0)), "Wall time between span_start and span_end. Millisecond resolution on LuaJIT; whole seconds (a multiple of 1000) on plain Lua."),
    },
  },
  {
    type = "progress",
    doc = "Progress of a long task (`ctx:progress(task, percentage, message)`).",
    fields = {
      field("task", v.string(), "Which task.", "optional"),
      field("percentage", v.number(), "0-100, when known.", "optional"),
      field("message", v.string(), "What is happening.", "optional"),
    },
  },
  {
    type = "milestone",
    doc = "A notable step was reached (`ctx:milestone(message)`).",
    fields = { field("message", v.string(), "What was reached.", "optional") },
  },
  {
    type = "log",
    doc = "A log line (`ctx:log(level, message, metadata)`).",
    fields = {
      field("level", M.types.LogLevel, "Severity."),
      field("message", v.string(), "The text."),
      field("metadata", v.unknown(), "Structured data the handler attached.", "optional"),
    },
  },
  {
    type = "diagnostic",
    doc = "Why an invocation failed or was refused: argv that does not parse, `ctx:fail`, an error raised by the handler, cancellation, a presentation host that could not start. This is the event that carries refusal messages: a client that shows errors must read it.",
    fields = {
      field("message", v.string(), "Human-readable reason."),
      field("exit_code", v.integer(), "The exit code the failure sets.", "optional"),
      field("level", M.types.LogLevel, "Severity, when it is not a failure (e.g. `error` for a host that did not resume).", "optional"),
      field("code", v.pipe(v.string(), v.pattern("^[a-z][a-z0-9_]*$")), "What failed, as a stable snake_case id a program can branch on (`clingy.error`, docs/ERRORS.md). The application's own codes, or Clingy's: `invalid_args`, `cancelled`, `presentation_failed`.", "optional"),
      field("args", v.record(v.string(), v.unknown()), "What the code is about (ids, numbers, strings), as the code documents. Absent when it has none (Clingy leaves out an empty table).", "optional"),
    },
  },
  {
    type = "result",
    title = "CommandResult",
    doc = "The command's output value: `ctx:result(data, message)`, or the value its handler returned (also when the command failed, unless it already emitted a result).",
    fields = {
      field("data", v.unknown(), "The value. An empty Lua table encodes as `[]`.", "optional"),
      field("message", v.string(), "Human-readable summary.", "optional"),
    },
  },
  {
    type = "process_start",
    doc = "A managed process (`ctx:spawn`) started. `process_id` identifies it.",
    fields = {
      field("argv", v.array(v.string()), "Its command line."),
      field("mode", v.string(), "`capture`, `inherit`, `interactive` or `protocol`."),
    },
  },
  {
    type = "process_output",
    doc = "Captured output of a managed process.",
    fields = {
      field("stream", M.types.Stream, "Which stream."),
      field("data", v.string(), "The text, as captured."),
    },
  },
  {
    type = "process_exit",
    doc = "A managed process was reaped.",
    fields = { field("exit_code", v.integer(), "Its exit code.") },
  },
  {
    type = "process_ipc_send",
    doc = "A control message was sent to a managed process.",
    fields = { field("message", v.unknown(), "The message.") },
  },
  {
    type = "signal",
    doc = "An OS signal reached the invocation.",
    fields = {
      field("raw_signal", v.union({ v.string(), v.integer() }), "As received (`SIGINT`, `2`, ...)."),
      field("signal", v.string(), "Normalized: `interrupt`, `terminate`, `hangup`, or `signal_<n>`."),
      field("count", v.integer(), "How many times this signal arrived during the invocation.", "optional"),
    },
  },
}

---@type clingy.protocol.Message[]
M.events = {}
---@type table<string, clingy.protocol.Message>
M.event_by_type = {}
for _, spec in ipairs(event_specs) do
  local msg = message(M.EVENTS, M.event_envelope, spec, v.loose_object, v.strict_object)
  M.events[#M.events + 1] = msg
  M.event_by_type[msg.type] = msg
end

-- ---------------------------------------------------------------------------
-- clingy.session.v1: messages (session -> client)
-- ---------------------------------------------------------------------------

M.session_envelope = {
  field("session_sequence", v.pipe(v.integer(), v.min_value(1)), "1, 2, 3, ... over the session's own messages (events keep their per-invocation `sequence`)."),
  field("timestamp", v.integer(), "Unix time in seconds."),
}

local session_specs = {
  {
    type = "session_ready",
    doc = "First message, sent before any request is read.",
    fields = {
      field("app_name", v.string(), "The app's name.", "optional"),
      field("version", v.string(), "The app's version.", "optional"),
      field("transport", v.string(), "How the client is connected: `stdio`, `unix`, or a host's own name.", "optional"),
      field("commands", v.array(M.types.Command), "Every node of the command graph, root first, so a client can build menus and forms without parsing help."),
    },
  },
  {
    type = "prompt",
    doc = "A handler called `ctx:confirm` or `ctx:prompt`; the invocation waits for a `prompt_response` with this `prompt_id`.",
    fields = {
      field("request_id", Id(), "The request whose invocation asks."),
      field("prompt_id", Id(), "Answer with this id."),
      field("prompt_type", M.types.PromptType, "What kind of answer."),
      field("prompt", v.string(), "The question.", "optional"),
      field("default", v.unknown(), "What a `null` or missing answer means.", "optional"),
    },
  },
  {
    type = "request_finish",
    doc = "Exactly once per `invoke`: after the invocation's `invocation_finish`, or alone when it never ran (invalid request: exit 1; cancelled while queued or still queued at shutdown: exit 130).",
    fields = {
      field("request_id", Id(), "The finished request."),
      field("exit_code", v.integer(), "Its exit code."),
      field("status", M.types.Status, "How it ended."),
    },
  },
  {
    type = "diagnostic",
    title = "SessionDiagnostic",
    doc = "A request could not be decoded or applied: invalid JSON, schema issues, unknown type, a `cancel` or `prompt_response` that matches nothing. Not to be confused with the events.v1 `diagnostic`, which explains why an invocation failed.",
    fields = {
      field("message", v.string(), "What was wrong."),
      field("request_id", Id(), "The request it concerns, when it could be read.", "optional"),
    },
  },
  {
    type = "session_closed",
    doc = "Last message: the session ended (shutdown, or the client closed its side).",
    fields = {},
  },
}

---@type clingy.protocol.Message[]
M.session_messages = {}
---@type table<string, clingy.protocol.Message>
M.session_by_type = {}
for _, spec in ipairs(session_specs) do
  local msg = message(M.SESSION, M.session_envelope, spec, v.loose_object, v.strict_object)
  M.session_messages[#M.session_messages + 1] = msg
  M.session_by_type[msg.type] = msg
end

-- ---------------------------------------------------------------------------
-- clingy.session.v1: requests (client -> session)
-- ---------------------------------------------------------------------------

local request_specs = {
  {
    type = "invoke",
    title = "InvokeRequest",
    doc = "Run the app with `argv`, as if from a command line. Invocations run one at a time, in arrival order.",
    fields = {
      field("id", Id(), "Chosen by the client; unique among its open requests. Every message about this invocation carries it as `request_id`."),
      field("argv", v.array(v.string()), "The words after the program name."),
    },
  },
  {
    type = "prompt_response",
    title = "PromptResponseRequest",
    doc = "Answer an open `prompt`.",
    fields = {
      field("id", Id(), "The request that asked."),
      field("prompt_id", Id(), "The prompt's id."),
      field("value", v.unknown(), "The answer; missing or `null` takes the prompt's default.", "optional"),
    },
  },
  {
    type = "cancel",
    title = "CancelRequest",
    doc = "Cancel a queued or running request. Cancellation is cooperative: a running command stops at its next checkpoint.",
    fields = { field("id", Id(), "The request to cancel.") },
  },
  {
    type = "shutdown",
    title = "ShutdownRequest",
    doc = "Cancel the running request, finish the queued ones as interrupted, and close. Closing the input has the same effect.",
    fields = {},
  },
}

---@type clingy.protocol.Message[]
M.requests = {}
---@type table<string, clingy.protocol.Message>
M.request_by_type = {}
for _, spec in ipairs(request_specs) do
  -- Requests carry no protocol field. Unknown fields are dropped, not refused.
  local msg = message(nil, {}, spec, v.object, v.strict_object)
  M.requests[#M.requests + 1] = msg
  M.request_by_type[msg.type] = msg
end

-- ---------------------------------------------------------------------------
-- Validation
-- ---------------------------------------------------------------------------

---The declaration of a decoded message, by its protocol and type.
---@param value table
---@return clingy.protocol.Message?
function M.lookup(value)
  if type(value) ~= "table" then
    return nil
  end
  if value.protocol == M.EVENTS then
    return M.event_by_type[value.type]
  elseif value.protocol == M.SESSION then
    return M.session_by_type[value.type]
  elseif value.protocol == nil then
    return M.request_by_type[value.type]
  end
end

local function issues_text(issues)
  local out = {}
  for i, issue in ipairs(issues) do
    local keys = {}
    for j, segment in ipairs(issue.path or {}) do
      keys[j] = tostring(segment.key)
    end
    out[i] = (#keys > 0 and (table.concat(keys, ".") .. ": ") or "") .. issue.message
  end
  return table.concat(out, "; ")
end
M.issues_text = issues_text

---Validates a decoded message (an event, a session message or a request).
---`strict` refuses fields the protocol does not declare: Clingy's own tests
---use it so that nothing is emitted undocumented. Returns the parsed value.
---@param value any
---@param opts? { strict?: boolean }
---@return table? value
---@return string? error
function M.validate(value, opts)
  local msg = M.lookup(value)
  if not msg then
    if type(value) ~= "table" then
      return nil, "a message must be a JSON object"
    end
    return nil, string.format("unknown message: protocol %s, type %s", tostring(value.protocol), tostring(value.type))
  end
  local result = v.safe_parse((opts and opts.strict) and msg.strict or msg.schema, value)
  if not result.success then
    return nil, msg.type .. ": " .. issues_text(result.issues)
  end
  return result.output
end

return M
