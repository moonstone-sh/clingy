# Errors and extra fields

A program that runs a Clingy app (a script, an agent, a GUI over the
session) needs to know **what** failed, not only read a sentence. Clingy
gives every failure a place for a stable code and its arguments, and lets a
handler attach any other structured field to the events it emits. Both reach
`--json` (ndjson), the session protocol and presentation hosts unchanged.

## Structured errors: `clingy.error`

```lua
local c = require("clingy")

error(c.error("not_found", "no world 'x'", { kind = "world", ref = "x" }, { exit_code = 5 }), 0)
-- or, without unwinding:
ctx:fail(c.error("not_found", "no world 'x'", { kind = "world", ref = "x" }), 5)
```

`c.error(code, message, args?, opts?)` returns an error object:

| Field | |
| --- | --- |
| `code` | the code (below) |
| `message` | the sentence for people |
| `args` | a table: what the code is about |
| `exit_code` | `opts.exit_code`: the exit code it sets (default 1) |
| `extra` | `opts.extra`: more fields for its diagnostic |
| `clingy_error` | `true`: the marker `c.is_error(e)` checks |

It reads as its message: `tostring(e)`, `"..." .. e` and string methods
(`e:match(...)`, `e:find(...)`) work on the text, so code that treats errors
as strings keeps working.

Raised from a handler or passed to `ctx:fail`, it becomes the invocation's
`diagnostic`:

```json
{"protocol":"clingy.events.v1","type":"diagnostic","message":"no world 'x'","code":"not_found","args":{"kind":"world","ref":"x"},"exit_code":5,...}
```

`code` and `args` are declared, optional fields of the diagnostic
(docs/PROTOCOL_REFERENCE.md; Rust `code: Option<String>`, `args:
Option<Map<String, Value>>`). An empty `args` is left out.

Only a `clingy.error` contributes fields. Any other error value gives its
text only: its `message` field when that is a string, else its
`__tostring`, else `tostring` (a plain table never shows as `table: 0x...`
when it has a message). A table error's other keys are never copied into
the event: a library's error object may hold anything.

### Naming codes

- snake_case ASCII, starting with a letter: `^[a-z][a-z0-9_]*$` (enforced).
- Name what happened, not where: `not_found`, `already_exists`, `busy`,
  `network_error`; not `world_cmd_failed`.
- **A shipped code is never renamed, reused for something else or removed.**
  Clients branch on it. A code that is no longer raised stays documented.
- `args` holds ids, numbers and plain strings a client can use or format:
  `{ kind = "world", ref = "x" }`, not English (`"a world"`). Document each
  code's args; adding an optional arg is compatible, removing one is not.
- `message` may change wording at any time; the code may not.
- Map codes to exit codes by class (usage, not found, busy, ...) and document
  them; Clingy only carries the number.

An application keeps its own registry of codes (a table of code to exit
code, args and a description) and tests it: every code raised is registered
and documented.

### Clingy's own codes

| Code | When | Exit |
| --- | --- | --- |
| `invalid_args` | the command line did not parse | 1 |
| `cancelled` | the invocation was cancelled | 130 |
| `presentation_failed` | the presentation host could not start | 1 |

A failure Clingy can't classify (a handler raised a string, `ctx:fail("...")`)
has no code: read `message`. An application that wants every failure coded
wraps its handlers.

## Extra fields

Every emitter has its positional form, and a table form where the event's
own fields go by name and **any other string key is an extra field**:

| Positional | Table form |
| --- | --- |
| `ctx:progress(task, percent, message)` | `ctx:progress{ task =, percent = (or percentage =), message =, ... }` |
| `ctx:milestone(message)` | `ctx:milestone{ message =, ... }` |
| `ctx:log(level, message, metadata)` | `ctx:log{ level =, message =, metadata =, ... }` |
| `ctx:fail(message, exit_code)`, `ctx:fail(clingy_error, exit_code?)` | `ctx:fail{ message =, code =, args =, exit_code =, level =, ... }` |
| `ctx:result(data, message)` | `ctx:result(data, { message =, ... })` |

`ctx:result` is the exception: its first argument is the result's data, and a
table is a normal result, so its extra fields go in the second argument.
`ctx:fail`'s table form is a plain table (no metatable); an object with a
metatable gives its text only, as above.

```lua
ctx:result(plan_data, { dry_run = true, plan = items })
ctx:progress{ task = "download", percent = 40, file = "a.jar" }
```

Extra fields are encoded as they are: Clingy never drops or renames one, on
`--json`, the session (`event` lines) or the events a presentation host
receives. The JSON Schemas say `additionalProperties: true` for every
message; the Rust client keeps them in each payload's `extra` map (and
writes them back), the Python client in `raw`.

### Reserved fields

An extra field may not set a field the event already has:

- the envelope: `protocol`, `type`, `invocation_id`, `sequence`, `timestamp`,
  `span_id`, `parent_span_id`, `process_id`, `request_id`;
- the event's own fields: `progress` `task`, `percentage`, `message`;
  `milestone` `message`; `log` `level`, `message`, `metadata`;
  `diagnostic` `message`, `exit_code`, `level`, `code`, `args`; `result`
  `data`, `message`.

On a clash the event keeps its own value, and `clingy.events.collisions`
decides what else happens: `"ignore"` (the default), `"warn"` (one `warn`
log event per event type and field, per process) or `"error"` (raise: set it
in tests). The environment variable `CLINGY_FIELD_COLLISIONS` sets it too.
`clingy.events.ENVELOPE` and `clingy.events.FIELDS` hold the lists.
