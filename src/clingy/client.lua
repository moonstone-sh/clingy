---A clingy.session.v1 client in Lua: drives a session served elsewhere (a
---daemon's Unix socket, or any line connection) and can render its events
---through a local presentation host, so a command run remotely looks the
---same as one run in this process.
---
---  local client = require("clingy.client").connect_unix(path) -- LuaJIT, POSIX
---  local out = client:run({ "instance", "list" }, { host = my_host })
---  client:close()
---
---Every message is checked against clingy.protocol; unknown types are kept
---in out.messages and otherwise skipped.
local alter = require("alter")
local alter_jsonc = require("alter_jsonc")
local encode_json = require("clingy.presentation.composer").encode_json
local protocol = require("clingy.protocol")

local M = {}

---@class clingy.ClientConnection
---@field read fun(self: any): string? the next line, blocking; nil at the end
---@field write fun(self: any, line: string) one request line, without newline
---@field close? fun(self: any)

---@class clingy.ClientOutcome
---@field request_id string
---@field status "ok"|"failed"|"interrupted"
---@field exit_code integer
---@field messages table[] every message of the request, in order
---@field results any[] data of every result event
---@field result any the last result's data
---@field diagnostics string[] events.v1 diagnostics and session diagnostics about the request

---@class clingy.Client
---@field conn clingy.ClientConnection
---@field ready table the session_ready message
local Client = {}
Client.__index = Client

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

---@param conn clingy.ClientConnection
---@return clingy.Client
function M.new(conn)
  local self = setmetatable({ conn = conn, backlog = {}, next_id = 0, closed = false }, Client)
  local first = self:receive()
  if not first or first.protocol ~= protocol.SESSION or first.type ~= "session_ready" then
    error("clingy.client: the first message was not session_ready", 2)
  end
  self.ready = first
  return self
end

---Connects to require("clingy.session").serve_unix(app, path).
---@param path string
---@return clingy.Client
function M.connect_unix(path)
  return M.new(require("clingy.session_io").unix_connect(path))
end

---The next message from the session (decoded, validated), or nil at the end.
---@return table?
function Client:receive()
  while true do
    local line = self.conn:read()
    if line == nil then
      self.closed = true
      return nil
    end
    if not line:match("^%s*$") then
      local doc, err = alter_jsonc.parse(line)
      if not doc then
        error("clingy.client: not JSON on the protocol stream: " .. tostring(err and err.message or err), 2)
      end
      local message = without_null(doc:value_at({}))
      if protocol.lookup(message) then
        local _, problem = protocol.validate(message)
        if problem then
          error("clingy.client: " .. problem, 2)
        end
      end
      return message
    end
  end
end

---@param request table
function Client:send(request)
  self.conn:write(encode_json(request))
end

---@param argv string[]
---@param request_id? string
---@return string request_id
function Client:invoke(argv, request_id)
  if not request_id then
    self.next_id = self.next_id + 1
    request_id = "r" .. self.next_id
  end
  self:send({ type = "invoke", id = request_id, argv = argv })
  return request_id
end

function Client:cancel(request_id)
  self:send({ type = "cancel", id = request_id })
end

function Client:answer(request_id, prompt_id, value)
  self:send({ type = "prompt_response", id = request_id, prompt_id = prompt_id, value = value })
end

function Client:shutdown()
  self:send({ type = "shutdown" })
end

---The next message about `request_id` (nil: session-level); others wait in a backlog.
---@param request_id? string
---@return table?
function Client:next_for(request_id)
  local key = request_id or false
  local queued = self.backlog[key]
  if queued and #queued > 0 then
    return table.remove(queued, 1)
  end
  while true do
    local message = self:receive()
    if not message then
      return nil
    end
    local rid = message.request_id or false
    if rid == key then
      return message
    end
    self.backlog[rid] = self.backlog[rid] or {}
    table.insert(self.backlog[rid], message)
  end
end

---@class clingy.ClientWaitOptions
---@field host? table a presentation host: receives the events, answers the prompts
---@field answers? (fun(prompt: table): any)|table answers by prompt text, or in order (when no host answers)
---@field on_message? fun(message: table)

---Collects `request_id`'s messages until its request_finish.
---@param request_id string
---@param opts? clingy.ClientWaitOptions
---@return clingy.ClientOutcome
function Client:wait(request_id, opts)
  opts = opts or {}
  local host = opts.host
  local out = { request_id = request_id, messages = {}, results = {}, diagnostics = {} }
  local prompts = 0
  while true do
    local message = self:next_for(request_id)
    if not message then
      error("clingy.client: the session closed before request " .. request_id .. " finished", 2)
    end
    out.messages[#out.messages + 1] = message
    if opts.on_message then
      opts.on_message(message)
    end
    local kind = message.type
    if message.protocol == protocol.EVENTS then
      if kind == "result" then
        out.results[#out.results + 1] = message.data
        out.result = message.data
      elseif kind == "diagnostic" then
        out.diagnostics[#out.diagnostics + 1] = message.message
      end
      if host then
        if kind == "invocation_start" and host.start then
          host:start({ invocation_id = message.invocation_id, app_name = message.app_name, version = message.version })
        end
        if host.handle_event then
          host:handle_event(message)
        end
        if kind == "invocation_finish" and host.finish then
          host:finish({ status = message.status, exit_code = message.exit_code })
        end
      end
    elseif message.protocol == protocol.SESSION then
      if kind == "prompt" then
        prompts = prompts + 1
        local request = { type = message.prompt_type, prompt = message.prompt, default = message.default }
        local answer
        if host and host.prompt then
          answer = host:prompt(request)
        elseif type(opts.answers) == "function" then
          answer = opts.answers(message)
        elseif type(opts.answers) == "table" then
          answer = opts.answers[message.prompt or ""]
          if answer == nil then
            answer = opts.answers[prompts]
          end
        end
        self:answer(request_id, message.prompt_id, answer)
      elseif kind == "diagnostic" then
        out.diagnostics[#out.diagnostics + 1] = message.message
      elseif kind == "request_finish" then
        out.status, out.exit_code = message.status, message.exit_code
        return out
      end
    end
  end
end

---invoke + wait.
---@param argv string[]
---@param opts? clingy.ClientWaitOptions
---@return clingy.ClientOutcome
function Client:run(argv, opts)
  return self:wait(self:invoke(argv), opts)
end

---Shuts the session down, reads to session_closed, closes the connection.
function Client:close()
  if not self.closed then
    pcall(self.shutdown, self)
    while true do
      local ok, message = pcall(self.receive, self)
      if not ok or not message or (message.protocol == protocol.SESSION and message.type == "session_closed") then
        break
      end
    end
  end
  if self.conn.close then
    pcall(self.conn.close, self.conn)
  end
  self.closed = true
end

M.Client = Client

return M
