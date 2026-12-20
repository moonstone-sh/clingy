local scope_mod = require("clingy.scope")
local events_mod = require("clingy.events")
local errors_mod = require("clingy.errors")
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

-- Extra fields (docs/ERRORS.md#extra-fields). Every emitter takes its
-- positional form, or one table: its own fields by name, and any other
-- string key as an extra field, merged into the event as it is. Clingy never
-- drops or renames an extra field; one that names a reserved field (the
-- envelope, or the event's own) loses to the event's value, and
-- events.collisions says whether that is ignored, warned about or raised.

local warned = {}

local function collide(self, event_type, key)
  local policy = events_mod.collisions
  local text = ("clingy: the extra field '%s' of a %s event names a reserved field; the event's value is kept"):format(
    key,
    event_type
  )
  if policy == "error" then
    error(text, 4)
  elseif policy == "warn" and not warned[event_type .. "\0" .. key] then
    warned[event_type .. "\0" .. key] = true
    if self.bus then
      self.bus:emit("log", { level = "warn", message = text })
    end
  end
end

---Merges `extras` into `fields`: string keys only, reserved ones refused.
local function merge(self, event_type, fields, extras)
  if type(extras) ~= "table" then
    return fields
  end
  for k, v in pairs(extras) do
    if type(k) == "string" then
      if events_mod.reserved(event_type, k) then
        collide(self, event_type, k)
      else
        fields[k] = v
      end
    end
  end
  return fields
end

---Splits a table-form call: the event's own fields (by name, `aliases`
---mapping other names to them), and the rest as extras.
local function split(form, own, aliases)
  local fields, extras = {}, {}
  for k, v in pairs(form) do
    local name = aliases and aliases[k] or k
    if own[name] then
      fields[name] = v
    else
      extras[k] = v
    end
  end
  return fields, extras
end

local OWN = {
  progress = { task = true, percentage = true, message = true },
  milestone = { message = true },
  log = { level = true, message = true, metadata = true },
  diagnostic = { message = true, exit_code = true, level = true, code = true, args = true },
}

local function emit(self, event_type, fields, extras)
  if self.bus then
    self.bus:emit(event_type, merge(self, event_type, fields, extras))
  end
end

---Emits a progress event: `ctx:progress(task, percent, message)`, or
---`ctx:progress{ task =, percent = (or percentage =), message =, ... }`
---where other keys are extra fields.
function Context:progress(task, percent, msg)
  if type(task) == "table" then
    local fields, extras = split(task, OWN.progress, { percent = "percentage" })
    emit(self, "progress", fields, extras)
  else
    emit(self, "progress", { task = task, percentage = percent, message = msg })
  end
  self:checkpoint()
end

---Emits a milestone event: `ctx:milestone(message)` or
---`ctx:milestone{ message =, ... }`.
function Context:milestone(msg)
  if type(msg) == "table" then
    emit(self, "milestone", split(msg, OWN.milestone))
  else
    emit(self, "milestone", { message = msg })
  end
  self:checkpoint()
end

---Emits a structured log event: `ctx:log(level, message, metadata)` or
---`ctx:log{ level =, message =, metadata =, ... }`.
function Context:log(level, msg, metadata)
  local fields, extras
  if type(level) == "table" then
    fields, extras = split(level, OWN.log)
  else
    fields = { level = level, message = msg, metadata = metadata }
  end
  fields.level = fields.level or "info"
  emit(self, "log", fields, extras)
  self:checkpoint()
end

---Emits a result event: `ctx:result(data, message)`. Extra fields go in a
---table second argument, `ctx:result(data, { message =, ... })`: a table
---first argument is the result's data, so the single-table form does not
---apply here.
function Context:result(data, msg)
  self._result_emitted = true
  if type(msg) == "table" then
    local fields, extras = split(msg, { message = true })
    fields.data = data
    emit(self, "result", fields, extras)
  else
    emit(self, "result", { data = data, message = msg })
  end
end

---Marks execution failure and emits its diagnostic.
---
--- * `ctx:fail(message, exit_code)`: as before.
--- * `ctx:fail(err, exit_code?)` with a `clingy.error`: its message, `code`,
---   `args` and extra fields; its exit code unless one is given.
--- * `ctx:fail{ message =, code =, args =, exit_code =, level =, ... }`: a
---   plain table (no metatable) is the table form; other keys are extra fields.
--- * any other value: its text only (errors.message_of), no fields.
function Context:fail(msg_or_err, exit_code)
  local fields, extras
  if errors_mod.is_error(msg_or_err) then
    local e = msg_or_err
    fields = { message = e.message, code = e.code, args = e.args, exit_code = exit_code or e.exit_code }
    extras = e.extra
  elseif type(msg_or_err) == "table" and getmetatable(msg_or_err) == nil then
    fields, extras = split(msg_or_err, OWN.diagnostic)
    if fields.code ~= nil and not errors_mod.valid_code(fields.code) then
      error("ctx:fail: code must be snake_case, got " .. tostring(fields.code), 2)
    end
    fields.message = fields.message ~= nil and tostring(fields.message) or "failed"
    fields.exit_code = exit_code or fields.exit_code
  else
    fields = { message = errors_mod.message_of(msg_or_err), exit_code = exit_code }
  end
  if type(fields.args) == "table" and next(fields.args) == nil then
    fields.args = nil -- an empty table would encode as []
  end
  self._failed = true
  self._exit_code = fields.exit_code or 1
  fields.exit_code = self._exit_code
  emit(self, "diagnostic", fields, extras)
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
