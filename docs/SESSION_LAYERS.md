# Engine, session, transport

Clingy is a CLI engine. A session is something apart from parsing and executing commands: it is a long-lived
host that runs many invocations of the engine for one client. Neither of them moves bytes; transports do. This
note fixes where each boundary lies, so a GUI, a daemon or a test suite can host sessions without
re-implementing the protocol.

```text
           client (GUI, daemon client, test suite)
                │  clingy.session.v1 requests ▲ events.v1 + session.v1 messages
┌───────────────▼──────────────────────────────┴───────────────┐
│ transport   moves lines: read / poll / write / close          │  stdio, Unix socket, an HTTP/SSE host, memory
├──────────────────────────────────────────────────────────────┤
│ session     clingy.session: request decoding, queue, one run  │  knows requests and request ids,
│             at a time, prompts, cancel, request_finish        │  not streams or argv grammar
├──────────────────────────────────────────────────────────────┤
│ engine      app:run(argv, opts): graph, parse, lifecycle,     │  knows one invocation,
│             events.v1 to a presentation host                  │  not sessions
└──────────────────────────────────────────────────────────────┘
```

## The layers

**Engine** (`clingy.app`, `clingy.events`, `clingy.context`). `app:run(argv, opts)` parses, runs one
invocation and emits `clingy.events.v1` to a presentation host. Everything a session needs from it is an
`app:run` option, usable by any caller:

| option | what it gives |
| --- | --- |
| `presentation` | the host that receives the events and answers prompts (`handle_event`, `prompt`, ...) |
| `cancel` | a token `{ requested = false }`; setting `requested = true` stops the run at its next checkpoint |
| `invocation_id` | an id of the caller's choosing |
| `on_host_error` | `fun(err, phase, count)` for failures of the host (contained; reported once on stderr otherwise) |

The engine guarantees what a client relies on: `invocation_start` first and `invocation_finish` last for every
invocation (also when argv does not parse), `sequence` 1, 2, 3, ..., every line valid JSON.

**Session** (`clingy.session`). A `Session` turns requests into engine runs and engine events into messages:
it decodes and validates requests (Valua, `clingy.protocol`), queues invokes, runs one at a time, tags each
event with its `request_id`, round-trips prompts, applies `cancel` (queued: dropped; running: the cancel token;
at a prompt: immediately), and owes every invoke one `request_finish`. Its bridge to the engine is
`SessionHost`, a presentation host. It never touches a stream: it calls its transport.

```lua
local session = require("clingy.session")
session.serve(app)                               -- stdio, the whole loop
session.serve(app, { transport = t })            -- any transport
session.serve_unix(app, path)                    -- a Unix socket, one client at a time (LuaJIT, POSIX)

local s = session.new(app, t, { run_options = { ... } })  -- a host with its own loop:
s:start()             -- session_ready
s:accept(line)        -- one request line (queues invokes, applies cancel/prompt_response/shutdown)
s:step()              -- run the next queued invocation; false when none
s:close()             -- finish what is queued, session_closed, close the transport
```

**Transport.** Four functions; lines are whole JSON messages without their newline.

```lua
---@class clingy.SessionTransport
---@field name string                       -- session_ready.transport
---@field read fun(self): string?           -- next request line, blocking; nil when the client is gone
---@field poll? fun(self): string?          -- next line if one is ready, else nil at once
---@field write fun(self, line: string)     -- may raise when the client is gone: the session then stops
---@field close? fun(self)
```

`poll` is what lets a `cancel` reach a running command: the session calls it after every event. Without it, a
cancel reaches queued requests and open prompts only.

| transport | where | poll |
| --- | --- | --- |
| `session.stdio_transport()` / `stream_transport(input, output, poll)` | stdin/stdout, pipes, memory | LuaJIT (POSIX): yes; plain Lua, LuaJIT on Windows: no |
| `clingy.session_io.unix_listen(path)` → `:accept()`; `serve_unix` | LuaJIT on Linux, macOS, BSD | yes |
| a host's own (see HTTP/SSE below) | anything | whatever the host can do |

## Why this split

- **The engine stays one-shot and session-free.** Shell use, `--json` pipelines and sessions run the same
  `app:run`; the session adds no code path to parsing or handlers. A handler cannot tell whether it runs from a
  terminal or a session except through its presentation host, which is the existing extension point.
- **The session is protocol, not I/O.** Queueing, request ids, prompt routing and the finish guarantee are the
  part every host was re-implementing (modman's `serve`, its node's SSE runs, its MCP server). With transports
  as plain objects, each of them can reuse the session instead.
- **One invocation at a time.** Lua runs one handler at a time and handlers block (processes, files, network).
  Interleaving invocations would need every handler to yield; a queue is honest about that. A host that wants
  parallel runs starts several sessions (processes, or Lua states), which is what modman's node does with
  worker threads.
- **Transports are small and replaceable.** stdio covers a GUI spawning a child; a Unix socket covers a daemon
  with local clients; anything else (HTTP, WebSocket, an in-process queue) is four functions. Clingy does not
  depend on an HTTP server: hosts that have one (Meteorite) bring it.

## Unix socket

`session.serve_unix(app, path, { connections = n })` listens on `path` (mode 0600; a stale socket file is
replaced, a live one is an error) and serves one client at a time: each connection is a whole session
(`session_ready` ... `session_closed`); a client's `shutdown` ends its session, not the server. Other clients
wait in the listen backlog until the current one leaves. Clients: `Session::connect_unix` (Rust),
`Session.connect_unix` (Python), `require("clingy.client").connect_unix` (Lua).

## HTTP/SSE binding (design)

For hosts that already speak HTTP (modman's node on Meteorite). Not implemented in Clingy, which has no HTTP
server; the mapping is fixed here so hosts and clients agree.

| HTTP | session |
| --- | --- |
| `POST /v1/sessions` | open a session: `201`, `Location: /v1/sessions/{sid}`; the body is empty |
| `GET /v1/sessions/{sid}/messages` (`text/event-stream`) | the session's output: one SSE event per message, `event:` = `{protocol}` (`clingy.events.v1` or `clingy.session.v1`), `data:` = the JSON line unchanged, `id:` = a per-session counter so `Last-Event-ID` can resume |
| `POST /v1/sessions/{sid}/requests` (body: one request, `application/json`) | one request line; `202`. A body that is not a request still answers `202`: the refusal arrives as a session `diagnostic`, as on stdio |
| `DELETE /v1/sessions/{sid}` | `shutdown` |
| the SSE stream closes | the client is gone: like EOF on stdio |

On the host side this is a transport: `write` sends an SSE event on the open stream (and raises once it is
closed); `read` waits for the next request posted to that session; `poll` returns one if one is waiting. In
Meteorite terms, `write = sse:send(line, { event = protocol })`, `read/poll = sse:next(ms)` on a topic the
`POST .../requests` handler publishes to. Everything else (queue, prompts, cancel, request ids, the finish
guarantee) comes from `clingy.session`.

A client reads the SSE `data:` lines and hands them to the same decoder as stdio lines (`Message::from_line`,
`clingy_client.decode`), so one client codebase speaks both. What differs from the hand-built mapping in
modman's node today: the stream carries the session messages themselves (no `run`/`event`/`prompt`/`finish`
wrapper events), one stream serves many requests, and `invocation_start`/`invocation_finish` are not dropped.

## Clients

All three are checked against the same declarations (`src/clingy/protocol.lua` → `schemas/`, generated types)
and tested against `tests/fixtures/conformance_app.lua`, which emits every event and session message, over real
pipes under `lua` and `luajit` and over the Unix socket.

| client | where | what |
| --- | --- | --- |
| Rust | `clients/rust` (crate `clingy-client`) | serde types; `Session::spawn` / `connect_unix` / `from_streams`; per-request `RequestHandle` (own channel) or one stream (`recv`, or a sink callback for a GUI loop); `Outcome { status, exit_code, results, diagnostics, messages }` |
| Python | `clients/python/clingy_client` | dataclasses; `decode`, `validate` (JSON Schema, no dependency); `Session.spawn` / `connect_unix`, `run`, `wait(answers=...)`; `run_json` for one-shot `--json` runs |
| Lua | `clingy.client` | `connect_unix` or any line connection; `run`/`wait`; replays events into a local presentation host |

`Outcome.diagnostics` collects both kinds of `diagnostic` (an invocation's failure and a session's refusal of a
request): a client reading only one of them misses refusals.

Open, not done here: concurrent clients on one socket (today they queue in the backlog), Windows local
transport (named pipe or AF_UNIX), and serving the HTTP/SSE binding from a Clingy-side helper once Meteorite is
a dependency a CLI can afford.
