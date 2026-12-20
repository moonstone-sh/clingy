local scope_mod = require("clingy.scope")
local process_mod = require("clingy.process")

local M = {}

local Context = {}
Context.__index = Context

-- Cooperative cancellation. A host (for example clingy.session) sets
-- `token.requested = true`; the invocation stops at its next checkpoint:
-- ctx:progress, ctx:milestone, ctx:log, the start of ctx:span, an open
-- prompt, or an explicit ctx:checkpoint(). The run then finishes with
-- status "interrupted" and exit code 130.
local Cancelled = {}
Cancelled.__index = Cancelled
Cancelled.__tostring = function(self)
  return self.message
end

---@param reason? string
---@return table
function M.cancellation(reason)
  return setmetatable({ clingy_cancelled = true, message = reason or "cancelled" }, Cancelled)
end

---@param err any
---@return boolean
function M.is_cancellation(err)
  return type(err) == "table" and err.clingy_cancelled == true
end

M.CANCEL_EXIT_CODE = 130

function Context.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Context)
  self.args = opts.args or {}
  self.route = opts.route or {}
  self.passthrough = opts.passthrough or {}
  self.target_node = opts.target_node
  self.bus = opts.bus
  self.presentation = opts.presentation or opts.composer
  ---@deprecated Use ctx.presentation instead; ctx.composer is a transitional compatibility alias
  self.composer = self.presentation
  self.app = opts.app
  ---@type { requested: boolean, reason?: string }?
  self.cancel = opts.cancel
  self._scopes = {}
  self._failed = false
  self._exit_code = 0
  return self
end

---Retrieves a typed argument value by its declaration Binding handle or string key.
---@generic O
---@param binding clingy.Binding<O>|string
---@return O?
function Context:get(binding)
  if type(binding) == "string" then
    return self.args[binding]
  end

  if type(binding) ~= "table" then
    return nil
  end

  -- 1. Check target node declaration map
  if self.target_node and self.target_node.decl_map then
    local b = self.target_node.decl_map[binding]
    if b and b.result_key then
      return self.args[b.result_key]
    end
  end

  -- 2. Check active route segments (from target node back up to root)
  if self.route then
    for i = #self.route, 1, -1 do
      local seg = self.route[i]
      if seg.node_ir and seg.node_ir.decl_map then
        local b = seg.node_ir.decl_map[binding]
        if b and b.result_key then
          return self.args[b.result_key]
        end
      end
    end
  end

  -- 3. Check entire application graph if accessible
  if self.app and self.app._graph then
    local g = self.app._graph.nodes or (self.app._graph.graph and self.app._graph.graph.nodes)
    if g then
      for _, n in pairs(g) do
        if n.decl_map and n.decl_map[binding] then
          local b = n.decl_map[binding]
          if b and b.result_key then
            return self.args[b.result_key]
          end
        end
      end
    end
  end

  return nil
end

---Creates a structured resource scope with deterministic LIFO defer unwind (Section 30, Invariant 23).
function Context:scope(fn)
  local scope = scope_mod.create_scope(nil, self)
  table.insert(self._scopes, scope)

  local ok, res = pcall(fn, scope)
  scope:unwind(ok and "success" or "error", not ok and res or nil)

  if not ok then
    error(res)
  end
  return res
end

---Spawns a managed child subprocess (Section 31, 32, Invariant 18).
function Context:spawn(opts)
  return process_mod.spawn(opts, self)
end

---Creates an execution span for telemetry and events.
---Whether cancellation of this invocation was requested.
---@return boolean
function Context:cancelled()
  return self.cancel ~= nil and self.cancel.requested == true
end

---Stops the invocation here if cancellation was requested.
function Context:checkpoint()
  if self:cancelled() then
    error(M.cancellation(self.cancel.reason), 0)
  end
end

function Context:span(name, fn)
  self:checkpoint()
  if not self.bus then
    if fn then return fn() end
    return nil
  end

  local span_id = self.bus:start_span(name)
  if fn then
    local ok, res = pcall(fn, span_id)
    self.bus:end_span(span_id, ok and "ok" or (M.is_cancellation(res) and "interrupted" or "error"))
    if not ok then
      error(res)
    end
    return res
  end
  return span_id
end

---Emits a progress event.
-- Extra fields a command attaches to an event (`code`, `args`, anything):
-- merged into it as they are. Clingy never drops or renames them; the
-- event's own fields and the envelope win a clash.
local function with_extra(fields, extra)
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      if type(k) == "string" and fields[k] == nil then
        fields[k] = v
      end
    end
  end
  return fields
end

---Extra fields carried by a raised error: a table error's string-keyed
---fields other than `message` (its text comes from tostring).
local function error_extra(err)
  if type(err) ~= "table" then
    return nil
  end
  local extra = {}
  for k, v in pairs(err) do
    local t = type(v)
    if type(k) == "string" and k ~= "message" and k ~= "exit_code" and t ~= "function" and t ~= "userdata" and t ~= "thread" then
      extra[k] = v
    end
  end
  return next(extra) and extra or nil
end

---`extra`: fields to merge into the event as they are (see with_extra).
function Context:progress(task, percent, msg, extra)
  if self.bus then
    self.bus:emit("progress", with_extra({
      task = task,
      percentage = percent,
      message = msg,
    }, extra))
  end
  self:checkpoint()
end

---Emits a milestone event.
function Context:milestone(msg, extra)
  if self.bus then
    self.bus:emit("milestone", with_extra({
      message = msg,
    }, extra))
  end
  self:checkpoint()
end

---Emits a structured log event.
function Context:log(level, msg, metadata, extra)
  if self.bus then
    self.bus:emit("log", with_extra({
      level = level or "info",
      message = msg,
      metadata = metadata,
    }, extra))
  end
  self:checkpoint()
end

---Emits a result event.
function Context:result(data, msg, extra)
  self._result_emitted = true
  if self.bus then
    self.bus:emit("result", with_extra({
      data = data,
      message = msg,
    }, extra))
  end
end

---Marks execution failure. `extra`: fields merged into the diagnostic as
---they are (a command's `code`, `args`, ...). A table error brings its own
---fields too (all but `message`), and a numeric `exit_code` of its own
---when the caller gives none.
function Context:fail(msg_or_err, exit_code, extra)
  local own = error_extra(msg_or_err)
  if exit_code == nil and type(msg_or_err) == "table" and type(msg_or_err.exit_code) == "number" then
    exit_code = msg_or_err.exit_code
  end
  self._failed = true
  self._exit_code = exit_code or 1
  if self.bus then
    self.bus:emit("diagnostic", with_extra(with_extra({
      message = tostring(msg_or_err),
      exit_code = self._exit_code,
    }, extra), own))
  end
end

---Prompts user for confirmation via PresentationHost (Section 40, HOST-INV-11).
function Context:confirm(prompt, opts)
  opts = opts or {}
  return self:prompt({
    type = "confirm",
    prompt = prompt,
    default = opts.default ~= nil and opts.default or false,
    timeout_ms = opts.timeout_ms,
  })
end

---Sends an interactive prompt request to the PresentationHost.
---@param request { type: "confirm"|"text", prompt: string, default?: any, timeout_ms?: integer }
---@return any
function Context:prompt(request)
  request = request or {}
  if self.presentation and self.presentation.prompt then
    local ok, res = pcall(function()
      return self.presentation:prompt(request)
    end)
    if ok and res ~= nil then
      return res
    elseif not ok then
      if M.is_cancellation(res) then
        error(res, 0)
      end
      error("Prompt failed in PresentationHost: " .. tostring(res), 2)
    end
  end
  local prompt_mod = require("clingy.presentation.prompt")
  return prompt_mod.fallback(request)
end

M.Context = Context

function M.create_context(opts)
  return Context.new(opts)
end

return M
