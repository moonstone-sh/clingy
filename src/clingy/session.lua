---Session mode: serve one Clingy app to a long-lived client (a GUI, an editor,
---a test driver) over line-delimited JSON. See docs/SESSION_PROTOCOL.md.
---
---Requests arrive one per line on `input`; output is the app's ordinary
---clingy.events.v1 stream, each event tagged with the `request_id` that caused
---it, plus a few session-level messages (protocol clingy.session.v1).
---Invocations run one at a time; requests that arrive meanwhile are queued.
local v = require("valua")
local alter = require("alter")
local alter_jsonc = require("alter_jsonc")
local base = require("clingy.presentation.host").PresentationHost
local context_mod = require("clingy.context")
local encode_json = require("clingy.presentation.composer").encode_json

local M = {}

M.PROTOCOL = "clingy.session.v1"

-- ---------------------------------------------------------------------------
-- Request schemas
-- ---------------------------------------------------------------------------

local id = v.pipe(v.string(), v.non_empty())

---@type table<string, any>
M.request_schemas = {
  invoke = v.object({ type = v.literal("invoke"), id = id, argv = v.array(v.string()) }),
  prompt_response = v.object({
    type = v.literal("prompt_response"),
    id = id,
    prompt_id = id,
    value = v.optional(v.unknown()),
  }),
  cancel = v.object({ type = v.literal("cancel"), id = id }),
  shutdown = v.object({ type = v.literal("shutdown") }),
}

---@class clingy.SessionRequest
---@field type "invoke"|"prompt_response"|"cancel"|"shutdown"
---@field id? string
---@field argv? string[]
---@field prompt_id? string
---@field value? any

---JSON null decodes to alter.NULL; requests use plain nil.
---@param value any
---@return any
local function without_null(value)
  if value == alter.NULL then
    return nil
  end
  if type(value) == "table" then
    local copy = {}
    for k, item in pairs(value) do
      copy[k] = without_null(item)
    end
    return copy
  end
  return value
end

---Decode and validate one request line.
---@param line string
---@return clingy.SessionRequest? request
---@return string? error
---@return string? id the request id, when one could be read from an invalid request
---@return string? type the request type, when one could be read from an invalid request
function M.decode_request(line)
  local doc, parse_err = alter_jsonc.parse(line)
  if not doc then
    local message = type(parse_err) == "table" and (parse_err.message or parse_err.code) or parse_err
    return nil, "invalid JSON: " .. tostring(message)
  end
  local value = without_null(doc:value_at({}))
  if type(value) ~= "table" then
    return nil, "a request must be a JSON object"
  end
  local raw_id = type(value.id) == "string" and value.id or nil
  local raw_type = type(value.type) == "string" and value.type or nil
  local schema = M.request_schemas[value.type]
  if not schema then
    return nil, "unknown request type " .. tostring(value.type), raw_id, raw_type
  end
  local result = v.safe_parse(schema, value)
  if not result.success then
    local issues = {}
    for i, issue in ipairs(result.issues) do
      local keys = {}
      for j, segment in ipairs(issue.path or {}) do
        keys[j] = tostring(segment.key)
      end
      issues[i] = (#keys > 0 and (table.concat(keys, ".") .. ": ") or "") .. issue.message
    end
    return nil, "invalid " .. value.type .. " request: " .. table.concat(issues, "; "), raw_id, raw_type
  end
  return result.output
end

-- ---------------------------------------------------------------------------
-- Command summary (session_ready.commands)
-- ---------------------------------------------------------------------------

---A JSON-safe summary of the command graph: one entry per node, with the
---words that reach it, its description, whether it runs, and its declarations.
---@param app table
---@return table[]
function M.commands(app)
  local graph = require("clingy").reflect(app)
  local out = {}
  local function declaration(binding_id)
    local b = graph.bindings[binding_id]
    if not b then
      return nil
    end
    local schema = type(b.schema) == "table" and b.schema or {}
    local occurrence = b.occurrence or {}
    return {
      key = b.result_key,
      kind = b.kind,
      names = b.names,
      required = (occurrence.min or 0) > 0,
      multiple = occurrence.max == "many",
      type = schema.type,
      choices = schema.options,
    }
  end
  local function visit(node_id, words)
    local node = graph.nodes[node_id]
    if not node then
      return
    end
    local declarations = {}
    for _, binding_id in ipairs(node.bindings or {}) do
      local d = declaration(binding_id)
      if d then
        declarations[#declarations + 1] = d
      end
    end
    out[#out + 1] = {
      path = words,
      description = node.metadata and node.metadata.description or nil,
      runnable = node.handler ~= nil,
      declarations = declarations,
    }
    for _, child in ipairs(node.child_order or {}) do
      local child_words = {}
      for i, w in ipairs(words) do
        child_words[i] = w
      end
      child_words[#child_words + 1] = child
      visit(node_id .. "." .. child, child_words)
    end
  end
  visit(graph.root, {})
  return out
end

-- ---------------------------------------------------------------------------
-- Session
-- ---------------------------------------------------------------------------

---@class clingy.SessionOptions
---@field input? { read: fun(self: any, fmt: string): string? } line source; default: clingy.session_io.stdio()
---@field output? { write: fun(self: any, ...: string), flush?: fun(self: any) } (io.stdout by default)
---@field poll? fun(): string? non-blocking read of one complete line, or nil (default: the one session_io.stdio() gives with the default input). Without it, cancel takes effect only at prompts and for queued requests.

---@class clingy.Session
---@field app table
---@field input table
---@field output table
---@field poll? fun(): string?
---@field queue clingy.SessionRequest[]
---@field closing boolean
---@field sequence integer
---@field current? { id: string, cancel: { requested: boolean, reason?: string }, prompt?: { prompt_id: string, answer?: any, answered?: boolean } }
local Session = {}
Session.__index = Session

---@param fields table
function Session:send(fields)
  self.output:write(encode_json(fields), "\n")
  if self.output.flush then
    self.output:flush()
  end
end

---A session-level message (protocol clingy.session.v1, its own sequence).
---@param kind string
---@param fields table
function Session:send_session(kind, fields)
  self.sequence = self.sequence + 1
  fields.protocol = M.PROTOCOL
  fields.type = kind
  fields.session_sequence = self.sequence
  fields.timestamp = os.time()
  self:send(fields)
end

---@param message string
---@param request_id? string
function Session:diagnostic(message, request_id)
  self:send_session("diagnostic", { message = message, request_id = request_id })
end

---@param request_id string
---@param exit_code integer
function Session:finish(request_id, exit_code)
  local status = "ok"
  if exit_code == context_mod.CANCEL_EXIT_CODE then
    status = "interrupted"
  elseif exit_code ~= 0 then
    status = "failed"
  end
  self:send_session("request_finish", { request_id = request_id, exit_code = exit_code, status = status })
end

---Handle a request that arrived while an invocation is running (or while idle,
---for everything except invoke). Returns true when the request was consumed.
---@param request clingy.SessionRequest
function Session:dispatch_side(request)
  local current = self.current
  if request.type == "cancel" then
    if current and current.id == request.id then
      current.cancel.requested = true
      current.cancel.reason = "cancelled by client"
      return
    end
    for i, queued in ipairs(self.queue) do
      if queued.id == request.id then
        table.remove(self.queue, i)
        self:finish(request.id, context_mod.CANCEL_EXIT_CODE)
        return
      end
    end
    self:diagnostic("no running or queued request with id " .. tostring(request.id), request.id)
  elseif request.type == "prompt_response" then
    local prompt = current and current.prompt
    if current and current.id == request.id and prompt and prompt.prompt_id == request.prompt_id then
      prompt.answer, prompt.answered = request.value, true
    else
      self:diagnostic("no open prompt " .. tostring(request.prompt_id) .. " for request " .. tostring(request.id), request.id)
    end
  elseif request.type == "shutdown" then
    self.closing = true
    if current then
      current.cancel.requested = true
      current.cancel.reason = "session shutting down"
    end
  else -- invoke
    self.queue[#self.queue + 1] = request
  end
end

---Decode one line and route it; invalid requests become diagnostics.
---@param line string
function Session:accept(line)
  if line:match("^%s*$") then
    return
  end
  local request, err, raw_id, raw_type = M.decode_request(line)
  if not request then
    self:diagnostic(err --[[@as string]], raw_id)
    -- An invoke that cannot run still owes its client a finish.
    if raw_id and raw_type == "invoke" then
      self:finish(raw_id, 1)
    end
    return
  end
  self:dispatch_side(request)
end

---Drain whatever input is available without blocking (requires opts.poll).
function Session:pump()
  if not self.poll then
    return
  end
  while true do
    local line = self.poll()
    if not line then
      return
    end
    self:accept(line)
  end
end

---Block for the next line. EOF closes the session (and cancels the current run).
---@return boolean got_line
function Session:read_blocking()
  local line = self.input:read("*l")
  if line == nil then
    self:dispatch_side({ type = "shutdown" })
    return false
  end
  self:accept(line)
  return true
end

-- The presentation host for one invocation: forwards events, tagged, and turns
-- prompts into prompt messages answered by prompt_response requests.
---@class clingy.SessionHost
local SessionHost = setmetatable({}, { __index = base })
SessionHost.__index = SessionHost

---@param session clingy.Session
---@param request_id string
function SessionHost.new(session, request_id)
  local self = setmetatable(base.new(), SessionHost)
  self.session = session
  self.request_id = request_id
  self.prompts = 0
  return self
end

function SessionHost:handle_event(event)
  base.handle_event(self, event)
  event.request_id = self.request_id
  self.session:send(event)
  -- A cancel that arrived meanwhile is seen by the next ctx checkpoint.
  self.session:pump()
end

function SessionHost:prompt(request)
  local session, current = self.session, self.session.current
  assert(current and current.id == self.request_id, "prompt outside its request")
  self.prompts = self.prompts + 1
  local prompt = { prompt_id = self.request_id .. ":" .. self.prompts }
  current.prompt = prompt
  session:send_session("prompt", {
    request_id = self.request_id,
    prompt_id = prompt.prompt_id,
    prompt_type = request.type or "confirm",
    prompt = request.prompt,
    default = request.default,
  })
  while not prompt.answered and not current.cancel.requested do
    if not session:read_blocking() then
      break
    end
  end
  current.prompt = nil
  if current.cancel.requested then
    error(context_mod.cancellation(current.cancel.reason), 0)
  end
  -- Never return nil: Clingy would fall back to reading the terminal.
  if prompt.answer == nil then
    if request.default ~= nil then
      return request.default
    end
    return request.type == "text" and "" or false
  end
  return prompt.answer
end

---@param request clingy.SessionRequest
function Session:run(request)
  local cancel = { requested = false }
  self.current = { id = assert(request.id), cancel = cancel }
  local code = self.app:run(request.argv, {
    presentation = SessionHost.new(self, request.id),
    cancel = cancel,
  })
  self.current = nil
  self:finish(request.id, code)
end

---Serve `app` until shutdown or end of input. Returns 0.
---@param app table a Clingy app (c.create)
---@param opts? clingy.SessionOptions
---@return integer
function M.serve(app, opts)
  opts = opts or {}
  local input, poll = opts.input, opts.poll
  if not input then
    -- Flavored: a pollable stdin where the runtime has one (session_io@luajit).
    input, poll = require("clingy.session_io").stdio()
  end
  local self = setmetatable({
    app = app,
    input = input,
    output = opts.output or io.stdout,
    poll = poll,
    queue = {},
    closing = false,
    sequence = 0,
  }, Session)
  self:send_session("session_ready", {
    app_name = app._graph and app._graph.name,
    version = app._graph and app._graph.version,
    commands = M.commands(app),
  })
  while not self.closing do
    local request = table.remove(self.queue, 1)
    if request then
      self:run(request)
    elseif not self:read_blocking() then
      break
    end
  end
  -- Requests still queued at shutdown never ran: tell the client.
  for _, queued in ipairs(self.queue) do
    self:finish(queued.id, context_mod.CANCEL_EXIT_CODE)
  end
  self:send_session("session_closed", {})
  return 0
end

M.Session = Session
M.SessionHost = SessionHost

return M
