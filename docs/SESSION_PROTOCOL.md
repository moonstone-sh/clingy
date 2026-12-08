# Session protocol (`clingy.session.v1`)

Session mode serves one Clingy app to a long-lived client — a desktop app, an
editor, a test driver — over line-delimited JSON on a pair of streams
(normally the child process's stdin and stdout). One process runs many
invocations, so the client pays the start-up cost once and can answer prompts.

```lua
local session = require("clingy.session")
os.exit(session.serve(app)) -- stdin/stdout; or { transport = ... } / { input = ..., output = ..., poll = ... }
```

`serve` returns when the client sends `shutdown` or closes the input. The session is a layer of its own over
the engine, and the streams are a replaceable transport (a Unix socket ships too): see
[SESSION_LAYERS.md](SESSION_LAYERS.md). Every field of every message is in the generated
[PROTOCOL_REFERENCE.md](PROTOCOL_REFERENCE.md) and the JSON Schema files in [`schemas/`](../schemas/); typed
clients for Rust, Python and Lua are described in SESSION_LAYERS.md.

## Requests (client → app)

One JSON object per line. Requests are validated with Valua
(`session.request_schemas`, declared in `clingy.protocol`); an invalid one
produces a `diagnostic` and the session keeps serving.

| `type` | Fields | Meaning |
| --- | --- | --- |
| `invoke` | `id`, `argv` (string array) | Run the app with `argv`, as if from a command line. `id` is chosen by the client and must be unique among its open requests. |
| `prompt_response` | `id`, `prompt_id`, `value` (any, optional) | Answer an open `prompt`. A missing or `null` value means "take the default". |
| `cancel` | `id` | Cancel a queued or running request. |
| `shutdown` | — | Stop after cancelling the running request. Closing the input has the same effect. |

## Messages (app → client)

Two kinds of line share the output:

1. **Invocation events** — the app's ordinary [`clingy.events.v1`](MACHINE_PROTOCOL.md)
   events (`invocation_start`, `span_start`, `progress`, `log`, `result`,
   `diagnostic`, `invocation_finish`, ...), unchanged except for one added
   field, `request_id`. Their `sequence` is per invocation. Every invocation
   has an `invocation_start` and an `invocation_finish`, also one whose argv
   does not parse.
2. **Session messages** — `protocol: "clingy.session.v1"`, with their own
   strictly increasing `session_sequence` and a `timestamp`. Both protocols
   have a `diagnostic`: tell them apart by `protocol`. The events.v1 one says
   why an invocation failed; the session one says a request could not be
   applied. A client that shows errors reads both.

| `type` | Fields | When |
| --- | --- | --- |
| `session_ready` | `app_name`, `version`, `transport`, `commands` | First line, before any request is read. `transport` is `stdio`, `unix`, or a host's own name. |
| `prompt` | `request_id`, `prompt_id`, `prompt_type` (`confirm`/`text`), `prompt`, `default` | A handler called `ctx:confirm` or `ctx:prompt`. The invocation waits for the matching `prompt_response`. |
| `request_finish` | `request_id`, `exit_code`, `status` (`ok`/`failed`/`interrupted`) | Exactly once per `invoke`, including invokes that were invalid (exit 1), cancelled while queued, or left queued at shutdown (exit 130). |
| `diagnostic` | `message`, `request_id` (when known) | A request could not be decoded or applied: invalid JSON, schema issues, unknown type, a `cancel` or `prompt_response` that matches nothing. |
| `session_closed` | — | Last line. |

`commands` lists every node of the command graph: `path` (the words that reach
it), `description`, `runnable`, and `declarations` (`key`, `kind`, `names`,
`required`, `multiple`, `type`, `choices`). A client can build menus and forms
from it without parsing help text.

## Scheduling

Invocations run **one at a time**, in arrival order. An `invoke` that arrives
while another runs is queued. While an invocation waits on a prompt, the
session keeps reading: other invokes queue, `cancel` and `shutdown` apply
immediately.

## Cancellation

Cancellation is cooperative. A cancelled invocation stops at its next
checkpoint — `ctx:progress`, `ctx:milestone`, `ctx:log`, the start of
`ctx:span`, an open prompt, or an explicit `ctx:checkpoint()` — and finishes
with status `interrupted` and exit code 130. Open spans end as `interrupted`.
Long loops that emit nothing can test `ctx:cancelled()`.

A cancel sent while an invocation runs is only seen if the session has a
`poll`: a function that returns one complete input line if one is available,
or `nil` immediately. Plain Lua cannot read a stream without blocking, so the
default streams come from the flavored module `clingy.session_io`:

| file | flavor | stdin |
| --- | --- | --- |
| `session_io@luajit.lua` | LuaJIT on Linux, macOS, BSD | `poll(2)` + `read(2)` through the FFI: mid-run cancel works |
| `session_io@luajit@windows.lua` | LuaJIT on Windows | `io.stdin`, no poll (`poll(2)` is absent; `WSAPoll` takes only sockets) |
| `session_io.lua` | everything else | `io.stdin`, no poll |

`moon sync` projects the right one for each consumer. A host can pass its own
`input` and `poll` instead. Without `poll`, `cancel` still applies to queued
requests and open prompts. `tests/session_pipe.py` checks both behaviours over
a real pipe under `lua` and `luajit`.
Any `app:run` caller can use the same mechanism by passing
`{ cancel = token }` and setting `token.requested = true`.

## Example

```text
→ {"type":"invoke","id":"r1","argv":["instance","remove","fx"]}
← {"protocol":"clingy.events.v1","type":"invocation_start","request_id":"r1",...}
← {"protocol":"clingy.session.v1","type":"prompt","request_id":"r1","prompt_id":"r1:1","prompt_type":"confirm","prompt":"Forget fx?","default":false,...}
→ {"type":"prompt_response","id":"r1","prompt_id":"r1:1","value":true}
← {"protocol":"clingy.events.v1","type":"result","request_id":"r1","data":{"removed":true},...}
← {"protocol":"clingy.events.v1","type":"invocation_finish","request_id":"r1","status":"ok",...}
← {"protocol":"clingy.session.v1","type":"request_finish","request_id":"r1","exit_code":0,"status":"ok",...}
```
