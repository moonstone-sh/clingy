---Structured errors (docs/ERRORS.md): a failure a program can branch on.
---
---`clingy.error(code, message, args?, opts?)` makes one; raise it with
---`error(e, 0)` or pass it to `ctx:fail(e)`. Its diagnostic carries `code`
---and `args` next to `message`, on every output (`--json`, the session,
---presentation hosts). It still reads as its message: `tostring(e)`,
---`"..." .. e` and string methods (`e:match(...)`) work on the text.
local M = {}

---Codes Clingy itself puts on its own diagnostics.
M.CODES = {
  invalid_args = "The command line did not parse (unknown option, missing argument, bad value).",
  cancelled = "The invocation was cancelled (exit 130).",
  presentation_failed = "The presentation host could not start.",
}

local Error = {}

Error.__tostring = function(self)
  return self.message
end

Error.__concat = function(a, b)
  return tostring(a) .. tostring(b)
end

-- Field reads first; then the string methods, on the message.
Error.__index = function(self, key)
  local method = string[key]
  if type(method) == "function" then
    return function(_, ...)
      return method(rawget(self, "message"), ...)
    end
  end
end

local CODE_PATTERN = "^[a-z][a-z0-9_]*$"

---Whether `code` is a well-formed code: snake_case ASCII, starting with a letter.
---@param code any
---@return boolean
function M.valid_code(code)
  return type(code) == "string" and code:match(CODE_PATTERN) ~= nil
end

---A structured error.
---@param code string stable snake_case id (docs/ERRORS.md): never renamed once shipped
---@param message string the sentence for people
---@param args? table what the code is about (ids, numbers, strings), encoded as a JSON object
---@param opts? { exit_code?: integer, extra?: table } the exit code it sets (default 1); extra fields for its diagnostic
---@return table
function M.error(code, message, args, opts)
  if not M.valid_code(code) then
    error(("clingy.error: code must be snake_case (%s), got %s"):format(CODE_PATTERN, tostring(code)), 2)
  end
  if type(message) ~= "string" then
    error("clingy.error: message must be a string, got " .. type(message), 2)
  end
  if args ~= nil and type(args) ~= "table" then
    error("clingy.error: args must be a table, got " .. type(args), 2)
  end
  opts = opts or {}
  if opts.exit_code ~= nil and (type(opts.exit_code) ~= "number" or opts.exit_code % 1 ~= 0) then
    error("clingy.error: exit_code must be an integer", 2)
  end
  if opts.extra ~= nil and type(opts.extra) ~= "table" then
    error("clingy.error: extra must be a table, got " .. type(opts.extra), 2)
  end
  return setmetatable({
    clingy_error = true,
    code = code,
    message = message,
    args = args,
    exit_code = opts.exit_code,
    extra = opts.extra,
  }, Error)
end

---Whether `e` was made by clingy.error.
---@param e any
---@return boolean
function M.is_error(e)
  return type(e) == "table" and rawget(e, "clingy_error") == true
end

---The text of any error value: its `message` field when it is a string,
---else its `__tostring`, else tostring (never "table: 0x..." for a table
---that has a message).
---@param err any
---@return string
function M.message_of(err)
  if type(err) == "table" then
    local message = rawget(err, "message")
    if type(message) == "string" then
      return message
    end
    local mt = getmetatable(err)
    if type(mt) == "table" and mt.__tostring then
      return tostring(err)
    end
  end
  return tostring(err)
end

return M
