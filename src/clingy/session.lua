---The session layer: one Clingy app served to a long-lived client (a GUI, an
---editor, a test driver, a daemon's clients) over a transport.
---See docs/SESSION_PROTOCOL.md and docs/SESSION_LAYERS.md.
---
---Three layers, each usable without the next:
---
--- * engine (clingy.app, clingy.events): parse argv, run one invocation,
---   emit clingy.events.v1 to a presentation host. Knows nothing of sessions.
--- * session (this module): a long-lived host that multiplexes invocations
---   over one connection: requests in (invoke, prompt_response, cancel,
---   shutdown), the invocations' events out tagged with their request id, plus
---   its own clingy.session.v1 messages. Invocations run one at a time;
---   requests that arrive meanwhile are queued. Knows nothing of streams.
--- * transport: moves lines. `stream_transport` (any read/write pair, stdio by
---   default) and `clingy.session_io.unix_listen` (a Unix socket on LuaJIT)
---   ship here; a host with its own I/O (an HTTP/SSE server, an event loop)
---   writes one with the same four functions.
local alter = require("alter")
local alter_jsonc = require("alter_jsonc")
local base = require("clingy.presentation.host").PresentationHost
local context_mod = require("clingy.context")
local encode_json = require("clingy.presentation.composer").encode_json
local protocol = require("clingy.protocol")

local M = {}

M.PROTOCOL = protocol.SESSION

-- ---------------------------------------------------------------------------
-- Request schemas (declared in clingy.protocol)
-- ---------------------------------------------------------------------------

---@type table<string, any>
M.request_schemas = {}
for _, request in ipairs(protocol.requests) do
  M.request_schemas[request.type] = request.schema
end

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
  local result = require("valua").safe_parse(schema, value)
  if not result.success then
    return nil, "invalid " .. value.type .. " request: " .. protocol.issues_text(result.issues), raw_id, raw_type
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

-- ---------------------------------------------------------------------------
-- Transports
-- ---------------------------------------------------------------------------

---What a session needs from a connection. Lines are whole JSON messages
---without their newline.
---@class clingy.SessionTransport
---@field name string reported to the client as session_ready.transport
---@field read fun(self: clingy.SessionTransport): string? the next request line, blocking; nil once the client is gone
---@field poll? fun(self: clingy.SessionTransport): string? the next request line if one is ready, else nil at once. Without it a cancel reaches only queued requests and open prompts.
---@field write fun(self: clingy.SessionTransport, line: string) send one message line; may raise once the client is gone
---@field close? fun(self: clingy.SessionTransport)

---A transport over a line reader and a writer: io.stdin/io.stdout, pipes,
---or in-memory streams in tests.
---@param input { read: fun(self: any, fmt: string): string? }
---@param output { write: fun(self: any, ...: string), flush?: fun(self: any) }
---@param poll? fun(): string?
---@param name? string default "stdio"
---@return clingy.SessionTransport
function M.stream_transport(input, output, poll, name)
  return {
    name = name or "stdio",
    read = function()
      return input:read("*l")
    end,
    poll = poll and function()
      return poll()
    end or nil,
    write = function(_, line)
      output:write(line, "\n")
      if output.flush then
        output:flush()
      end
    end,
  }
end

---The process's standard streams; flavored stdin (clingy.session_io): pollable
---where the runtime allows it.
---@return clingy.SessionTransport
function M.stdio_transport()
  local input, poll = require("clingy.session_io").stdio()
  return M.stream_transport(input, io.stdout, poll, "stdio")
end

-- ---------------------------------------------------------------------------
-- Session
-- ---------------------------------------------------------------------------

---@class clingy.SessionOptions
---@field transport? clingy.SessionTransport takes precedence over input/output/poll
---@field input? { read: fun(self: any, fmt: string): string? } line source; default: clingy.session_io.stdio()
---@field output? { write: fun(self: any, ...: string), flush?: fun(self: any) } (io.stdout by default)
---@field poll? fun(): string? non-blocking read of one complete line, or nil (default: the one session_io.stdio() gives with the default input). Without it, cancel takes effect only at prompts and for queued requests.
---@field run_options? table extra app:run options for every invocation (e.g. composer_mode, stderr, on_host_error)

---@class clingy.Session
---@field app table
---@field transport clingy.SessionTransport
---@field run_options table
---@field queue clingy.SessionRequest[]
---@field closing boolean
---@field gone boolean the client can no longer be written to
---@field sequence integer
---@field current? { id: string, cancel: { requested: boolean, reason?: string }, prompt?: { prompt_id: string, answer?: any, answered?: boolean } }
local Session = {}
Session.__index = Session

---A session over `transport`. Nothing is sent until `start`; `serve` runs
---the whole loop. Hosts with their own loop drive `start`, `accept`, `step`
---and `close` themselves.
---@param app table a Clingy app (c.create)
---@param transport clingy.SessionTransport
---@param opts? { run_options?: table }
---@return clingy.Session
function M.new(app, transport, opts)
  return setmetatable({
    app = app,
    transport = transport,
    run_options = (opts and opts.run_options) or {},
    queue = {},
    closing = false,
    gone = false,
    sequence = 0,
  }, Session)
end

---@param fields table
function Session:send(fields)
  if self.gone then
    return
  end
  local ok = pcall(self.transport.write, self.transport, encode_json(fields))
  if not ok then
    -- The client is gone: stop like a shutdown, without writing again.
    self.gone = true
    self:dispatch_side({ type = "shutdown" })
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

---Drain whatever input is available without blocking (needs transport.poll).
function Session:pump()
  local poll = self.transport.poll
  if not poll or self.gone then
    return
  end
  while true do
    local line = poll(self.transport)
    if not line then
      return
    end
    self:accept(line)
  end
end

---Block for the next line. EOF closes the session (and cancels the current run).
---@return boolean got_line
function Session:read_blocking()
  local line = not self.gone and self.transport:read() or nil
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

---Run one invocation through the engine, as the client's request `request`.
---@param request clingy.SessionRequest
function Session:run(request)
  local cancel = { requested = false }
  self.current = { id = assert(request.id), cancel = cancel }
  local run_opts = {}
  for k, value in pairs(self.run_options) do
    run_opts[k] = value
  end
  run_opts.presentation = SessionHost.new(self, request.id)
  run_opts.cancel = cancel
  local code = self.app:run(request.argv, run_opts)
  self.current = nil
  self:finish(request.id, code)
end

---Greet the client: session_ready with the command graph.
function Session:start()
  local graph = self.app._graph
  self:send_session("session_ready", {
    app_name = graph and graph.name,
    version = graph and graph.version,
    transport = self.transport.name,
    commands = M.commands(self.app),
  })
end

---Run the next queued invocation, if any. Returns whether one ran.
---@return boolean
function Session:step()
  if self.closing then
    return false
  end
  local request = table.remove(self.queue, 1)
  if not request then
    return false
  end
  self:run(request)
  return true
end

---Finish what is still queued (it never ran), say goodbye, close the transport.
function Session:close()
  for _, queued in ipairs(self.queue) do
    self:finish(queued.id, context_mod.CANCEL_EXIT_CODE)
  end
  self.queue = {}
  self:send_session("session_closed", {})
  if self.transport.close then
    pcall(self.transport.close, self.transport)
  end
end

---The whole loop: start, then run requests as they arrive until shutdown or
---the end of input, then close.
function Session:loop()
  self:start()
  while not self.closing do
    if not self:step() and not self:read_blocking() then
      break
    end
  end
  self:close()
end

---@param opts? clingy.SessionOptions
---@return clingy.SessionTransport
local function transport_from(opts)
  if opts.transport then
    return opts.transport
  end
  if not opts.input then
    -- Flavored: a pollable stdin where the runtime has one (session_io@luajit).
    local input, poll = require("clingy.session_io").stdio()
    return M.stream_transport(input, opts.output or io.stdout, poll, "stdio")
  end
  return M.stream_transport(opts.input, opts.output or io.stdout, opts.poll, "stdio")
end

---Serve `app` until shutdown or end of input. Returns 0.
---@param app table a Clingy app (c.create)
---@param opts? clingy.SessionOptions
---@return integer
function M.serve(app, opts)
  opts = opts or {}
  M.new(app, transport_from(opts), opts):loop()
  return 0
end

---Serve `app` on a Unix socket, one client at a time: each connection is a
---session of its own (session_ready ... session_closed); a client's shutdown
---ends its session, not the server. Other clients wait in the listen backlog.
---LuaJIT on POSIX only (clingy.session_io@luajit).
---@param app table
---@param path string socket path; created with mode 0600
---@param opts? { connections?: integer, run_options?: table, on_listen?: fun(path: string) } `connections`: stop after that many (default: serve forever)
---@return integer
function M.serve_unix(app, path, opts)
  opts = opts or {}
  local listener = require("clingy.session_io").unix_listen(path)
  if opts.on_listen then
    opts.on_listen(path)
  end
  local served = 0
  while not opts.connections or served < opts.connections do
    local transport = listener:accept()
    served = served + 1
    M.new(app, transport, opts):loop()
  end
  listener:close()
  return 0
end

M.Session = Session
M.SessionHost = SessionHost

return M
