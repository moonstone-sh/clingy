local parser = require("clingy.parser")
local events = require("clingy.events")
local composer_mod = require("clingy.composer")
local context_mod = require("clingy.context")
local errors_mod = require("clingy.errors")
local lifecycle = require("clingy.lifecycle")
local signals = require("clingy.signals")

local M = {}

local App = {}
App.__index = App

function App.new(graph, config)
  local self = setmetatable({}, App)
  self._graph = graph
  self._config = config or {}
  return self
end

function App:graph()
  return self._graph.graph or self._graph
end

---Generates formatted help text for a target node or subcommand path.
---@param node_or_path any Optional subcommand name, path table, or node
---@return string Formatted help text
function App:help(node_or_path)
  local help_mod = require("clingy.help")
  local target_node = self._graph.root
  local path_segs = {}

  if type(node_or_path) == "string" then
    if self._graph.root.children and self._graph.root.children[node_or_path] then
      target_node = self._graph.root.children[node_or_path]
      table.insert(path_segs, node_or_path)
    end
  elseif type(node_or_path) == "table" then
    if node_or_path.name and node_or_path.visible_options_by_name then
      target_node = node_or_path
    elseif #node_or_path > 0 then
      local cur = self._graph.root
      for _, seg_name in ipairs(node_or_path) do
        if cur.children and cur.children[seg_name] then
          cur = cur.children[seg_name]
          table.insert(path_segs, seg_name)
        end
      end
      target_node = cur
    end
  end

  return help_mod.format_help(self, target_node, path_segs)
end

---Parses argv without executing handlers. Returns parsed context data or raises error.
---@param argv table? Array of arguments (defaults to global arg)
---@return table Parsed result { route = ..., args = ..., passthrough = ..., target_node = ... }
function App:parse(argv)
  argv = argv or (type(arg) == "table" and arg or {})
  return parser.parse(self._graph, argv)
end

---Executes the full CLI lifecycle against the provided argv.
---@param argv table? Array of arguments
---@param opts table? Optional overrides: { presentation = ..., composer = ..., composer_mode = "...", stdout = ..., stderr = ..., invocation_id = ..., cancel = { requested = false }, on_host_error = fun(err, phase, count) }
---@return integer Exit code (0 for success, non-zero for error)
function App:run(argv, opts)
  argv = argv or (type(arg) == "table" and arg or {})
  opts = opts or {}

  -- Hidden Silent Endpoint for shell completion. `--__moonstone-complete` is
  -- the protocol's real name -- Clingy is its reference implementation, not
  -- its owner, so a shell bridge (or any consumer, e.g. Moonstone's own
  -- `moon exec` completion delegation) that probes for it isn't coupling
  -- itself to Clingy specifically: any tool, in any language or framework,
  -- that answers this exact wire format (see docs/COMPLETION_PROTOCOL.md)
  -- gets the same fast path. `--__clingy-complete` is kept as an alias for
  -- existing shell bridges already generated against it.
  if argv[1] == "--__clingy-complete" or argv[1] == "--__moonstone-complete" then
    local shell = argv[2] or "bash"
    local cword = nil
    local words = {}

    local i = 3
    while i <= #argv do
      local token = argv[i]
      if token:match("^%-%-cword=(%d+)$") then
        cword = tonumber(token:match("^%-%-cword=(%d+)$"))
      elseif token == "--cword" and argv[i + 1] then
        i = i + 1
        cword = tonumber(argv[i])
      else
        table.insert(words, token)
      end
      i = i + 1
    end

    cword = cword or #words

    local comp_mod = require("clingy.completion")
    local ok, resp = pcall(comp_mod.complete, self, { words = words, cword = cword })
    if ok and resp then
      local ok_render, output = pcall(comp_mod.render, resp, shell)
      if ok_render and output and output ~= "" then
        local out_stream = opts.stdout or io.stdout
        out_stream:write(output .. "\n")
      end
    end
    return 0
  end

  -- Hidden Silent Endpoint that prints the shell bridge itself (the same
  -- text `app:completion_script(shell, cmd_path)` returns), rather than a
  -- completion response. This is what makes standalone installation and
  -- Moonstone's lazy, on-demand registration the SAME mechanism instead of
  -- two: a human runs this once and sources/installs the output exactly
  -- like any other CLI's `completions <shell>` command; `moon exec`'s own
  -- completion delegation calls it lazily, the first time it needs a
  -- completion for a command nothing has registered yet, evals the result,
  -- and then defers to the shell's OWN normal dispatch (`complete -p`,
  -- `_normal`, `complete -C`) exactly as if that registration had always
  -- been there -- no protocol-specific parsing lives outside this app at
  -- all. `cmd_path` defaults to this app's own declared name; a caller
  -- that resolved the binary under a different invocation name should
  -- pass that name explicitly so the registration matches what the shell
  -- will actually look up.
  if argv[1] == "--__moonstone-complete-script" then
    local shell = argv[2] or "bash"
    local cmd_path = argv[3]
    local ok, script = pcall(self.completion_script, self, shell, cmd_path)
    if ok and script and script ~= "" then
      local out_stream = opts.stdout or io.stdout
      out_stream:write(script)
    end
    return 0
  end

  -- 1. Resolve Presentation Host (HOST-INV-01, HOST-INV-02, HOST-INV-03, Critique Amendment 5)
  local host = opts.presentation or opts.composer or self._config.presentation
  local is_default_composer = false

  if not host then
    is_default_composer = true
    local mode = opts.composer_mode
    if not mode then
      -- Inspect bootstrap flags from raw argv if present
      for _, arg_token in ipairs(argv) do
        if arg_token == "--json" then
          mode = "json"
          break
        elseif arg_token == "--plain" then
          mode = "plain"
          break
        elseif arg_token == "--quiet" then
          mode = "quiet"
          break
        end
      end
    end
    mode = mode or self._config.mode or "auto"

    host = composer_mod.create_composer({
      mode = mode,
      stdout = opts.stdout,
      stderr = opts.stderr,
      is_tty = opts.is_tty,
      capture = opts.capture,
    })
  elseif opts.composer_mode and host.mode then
    host.mode = (opts.composer_mode == "json") and "ndjson" or opts.composer_mode
  end

  local bus = events.create_bus(opts.invocation_id)

  -- Host failures are contained (HOST-INV-04) but never silent: the first one
  -- of an invocation goes to stderr, never to stdout, which may carry the
  -- protocol. `opts.on_host_error(err, phase, count)` replaces that report and
  -- sees every failure.
  local host_failures = 0
  local function host_call(phase, fn)
    local ok, err = pcall(fn)
    if ok then
      return
    end
    host_failures = host_failures + 1
    if opts.on_host_error then
      pcall(opts.on_host_error, err, phase, host_failures)
    elseif host_failures == 1 then
      local stderr = opts.stderr or io.stderr
      pcall(function()
        stderr:write(string.format(
          "clingy: presentation host failed in %s: %s (further host failures in this invocation are not reported)\n",
          phase, tostring(err)))
      end)
    end
  end

  -- 2. Subscribe Presentation Host to Event Bus with crash isolation (HOST-INV-04, Amendment 3)
  bus:on_any(function(evt)
    host_call("handle_event", function()
      if host.handle_event then
        host:handle_event(evt)
      end
    end)
  end)

  -- An invocation that ends before its lifecycle runs (its host did not start,
  -- its argv did not parse) still opens and closes like any other, so a
  -- client can rely on invocation_start first and invocation_finish last.
  local function fail_early(message, err, code)
    bus:emit("invocation_start", {
      app_name = self._graph.name,
      version = self._graph.version,
    })
    bus:emit("diagnostic", {
      message = message,
      code = code,
      exit_code = 1,
    })
    bus:emit("invocation_finish", {
      exit_code = 1,
      status = "failed",
    })
    host_call("finish", function()
      if host.finish then
        host:finish({
          status = "failed",
          exit_code = 1,
          error = err,
        })
      end
    end)
  end

  -- 3. Structured Scope Lifetime for Presentation Host (HOST-INV-06)
  local scope_mod = require("clingy.scope")
  local root_scope = scope_mod.create_scope()
  root_scope:defer(function()
    host_call("flush", function()
      if host.flush then host:flush() end
    end)
    host_call("close", function()
      if host.close then host:close() end
    end)
  end)

  -- 4. Host Start Demarcation prior to Parsing (HOST-INV-07, Amendment 1)
  if host.start then
    local ok_start, start_err = pcall(function()
      host:start({
        invocation_id = bus.invocation_id,
        app_name = self._graph.name,
        version = self._graph.version,
        argv = argv,
      })
    end)
    if not ok_start then
      fail_early("Fatal presentation initialization error: " .. tostring(start_err), start_err, "presentation_failed")
      root_scope:unwind("error", start_err)
      return 1
    end
  end

  -- 5. Parse argv
  local ok_parse, parsed_or_err = pcall(parser.parse, self._graph, argv)

  if not ok_parse then
    -- A usage error is for the user: drop the parser's source position.
    local message = tostring(parsed_or_err):gsub("^[^\n]-%.lua:%d+: ", "")
    fail_early(message, parsed_or_err, "invalid_args")
    root_scope:unwind("error", parsed_or_err)
    return 1
  end

  local parsed = parsed_or_err
  local target_node = parsed.target_node

  -- The words from the root to the target: route segments after the root.
  local command_path = {}
  for i = 2, #parsed.route do
    command_path[#command_path + 1] = parsed.route[i].node
  end

  -- If using default composer without explicit mode, adapt to parsed flags
  if is_default_composer and host.mode and not opts.composer_mode then
    local args = parsed.args or {}
    if args.json then
      host.mode = "ndjson"
    elseif args.plain then
      host.mode = "plain"
    elseif args.quiet then
      host.mode = "quiet"
    end
  end

  local ctx = context_mod.create_context({
    args = parsed.args,
    route = parsed.route,
    passthrough = parsed.passthrough,
    target_node = target_node,
    bus = bus,
    presentation = host,
    composer = host, -- backward-compatibility alias
    app = self,
    cancel = opts.cancel,
  })

  -- Build Lifecycle DAG
  local dag = lifecycle.create_dag()

  -- Add any custom stages declared on nodes along the route
  for _, seg in ipairs(parsed.route) do
    if seg.node_ir and seg.node_ir.stages then
      for _, st in ipairs(seg.node_ir.stages) do
        dag:add_stage(st)
      end
    end
  end

  local stage_runners = {
    bootstrap = function(c)
      c.bus:emit("invocation_start", {
        app_name = self._graph.name,
        version = self._graph.version,
        target_command = target_node.name,
        command_path = command_path,
      })
    end,

    run = function(c)
      if target_node.handler then
        local res = target_node.handler(c)
        -- The returned value is the result, also when the command failed
        -- (structured failure data), unless the handler failed after
        -- emitting its result itself.
        if res ~= nil and not (c._failed and c._result_emitted) then
          c:result(res)
        end
      end
    end,

    finalize = function(c, execute_err)
      local cancelled = context_mod.is_cancellation(execute_err)
      if cancelled then
        c:fail({ message = tostring(execute_err), code = "cancelled" }, context_mod.CANCEL_EXIT_CODE)
        c.bus:finalize_spans("interrupted")
      elseif execute_err then
        -- A clingy.error brings its code, args and exit code; any other
        -- value only its text (docs/ERRORS.md).
        if errors_mod.is_error(execute_err) then
          c:fail(execute_err)
        else
          c:fail(errors_mod.message_of(execute_err), 1)
        end
      end
      local status = cancelled and "interrupted" or (c._failed and "failed" or "ok")
      local exit_code = c._failed and (c._exit_code ~= 0 and c._exit_code or 1) or 0
      c.bus:emit("invocation_finish", {
        exit_code = exit_code,
        status = status,
      })
      host_call("finish", function()
        if host.finish then
          host:finish({
            status = status,
            exit_code = exit_code,
            error = execute_err,
          })
        end
      end)
    end,
  }

  local ok_dag, dag_err = pcall(function()
    dag:execute(ctx, stage_runners)
  end)

  root_scope:unwind(ok_dag and not ctx._failed and "success" or "error", dag_err)

  if not ok_dag or ctx._failed then
    return ctx._exit_code ~= 0 and ctx._exit_code or 1
  end

  return 0
end

---Handles an incoming signal for this app instance.
function App:handle_signal(sig, ctx)
  return signals.dispatch(sig, ctx, ctx and ctx.target_node or self._graph.root, ctx and ctx.route or {})
end

---Executes completion query against the application router.
---@param req { words?: string[], cword?: integer }|string[]
---@return table CompletionResponse
function App:complete(req)
  local comp_mod = require("clingy.completion")
  return comp_mod.complete(self, req)
end

---Generates shell completion integration script.
---@param shell string "bash"|"zsh"|"fish"|"powershell"
---@param cmd_path? string
---@return string
function App:completion_script(shell, cmd_path)
  local comp_mod = require("clingy.completion")
  return comp_mod.completion_script(self, shell, cmd_path)
end

M.App = App

function M.create_app(graph, config)
  return App.new(graph, config)
end

return M
