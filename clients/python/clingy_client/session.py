"""A small clingy.session.v1 client for test suites and scripts.

    from clingy_client import Session

    with Session.spawn(["luajit", "src/main.lua", "serve"], cwd=root) as s:
        out = s.run(["instance", "list"])
        assert out.ok, out.diagnostics
        print(out.result)

Every line the session writes is decoded into a typed message and, by
default, validated against the JSON Schema: a line that is not JSON, or not
valid, raises ProtocolError where it is read. Diagnostics of both protocols
(events.v1 `diagnostic`, session `diagnostic`) end up in Outcome.diagnostics,
so a refusal cannot go unnoticed.
"""
from __future__ import annotations

import json
import queue
import socket
import subprocess
import threading
import time
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, List, Optional, Sequence, Union

from . import ProtocolError, decode
from .messages import (
    CommandResult,
    Diagnostic,
    InvocationFinish,
    Prompt,
    RequestFinish,
    SessionClosed,
    SessionDiagnostic,
    SessionReady,
)
from .schema import validate as schema_validate

_CLOSED = object()

Answer = Union[Callable[[Prompt], Any], Dict[str, Any], Sequence[Any], None]


@dataclass
class Outcome:
    """What one invocation did."""

    request_id: Optional[str]
    status: str
    """ok, failed or interrupted."""
    exit_code: int
    messages: List[Any] = field(default_factory=list)
    """Every message of the request, in order."""
    results: List[Any] = field(default_factory=list)
    """`data` of every result event, in order."""
    diagnostics: List[str] = field(default_factory=list)
    """Every failure text: events.v1 diagnostic events and session diagnostics."""

    @property
    def ok(self) -> bool:
        return self.status == "ok"

    @property
    def result(self) -> Any:
        """The last result's data (what the command returned), or None."""
        return self.results[-1] if self.results else None

    @property
    def events(self) -> List[Any]:
        return [m for m in self.messages if getattr(m, "PROTOCOL", None) == "clingy.events.v1"]

    def of(self, kind: type) -> List[Any]:
        """The messages of one type, e.g. out.of(Progress)."""
        return [m for m in self.messages if isinstance(m, kind)]


def _collect(outcome: Outcome, message: Any) -> None:
    outcome.messages.append(message)
    if isinstance(message, CommandResult):
        outcome.results.append(message.data)
    elif isinstance(message, (Diagnostic, SessionDiagnostic)):
        outcome.diagnostics.append(message.message)


def _answer_for(answers: Answer, prompt: Prompt, index: int) -> Any:
    if answers is None:
        return None
    if callable(answers):
        return answers(prompt)
    if isinstance(answers, dict):
        return answers.get(prompt.prompt or "", answers.get(prompt.prompt_id))
    return answers[index] if index < len(answers) else None


class Session:
    """One session over a pair of line streams. Use spawn() or connect_unix()."""

    def __init__(self, reader, writer, *, process=None, close=None, strict: bool = True, timeout: float = 30.0):
        self._reader = reader
        self._writer = writer
        self.process = process
        self._close = close
        self.strict = strict
        self.timeout = timeout
        self._queue: "queue.Queue[Any]" = queue.Queue()
        self._backlog: Dict[Optional[str], List[Any]] = {}
        self._next_id = 0
        self.seen: List[Any] = []
        """Every message read so far, in order."""
        self._thread = threading.Thread(target=self._read_loop, name="clingy-session-reader", daemon=True)
        self._thread.start()
        first = self._take(timeout)
        if not isinstance(first, SessionReady):
            raise ProtocolError(f"the first message was not session_ready: {first!r}")
        self.ready: SessionReady = first

    # -- construction -------------------------------------------------------

    @classmethod
    def spawn(cls, argv: Sequence[str], *, cwd=None, env=None, stderr=None, strict: bool = True, timeout: float = 30.0):
        """Start a command that serves a session on stdio. stderr is inherited
        unless given (subprocess.DEVNULL, a file, subprocess.PIPE...)."""
        proc = subprocess.Popen(
            list(argv),
            cwd=cwd,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=stderr,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )
        try:
            return cls(proc.stdout, proc.stdin, process=proc, strict=strict, timeout=timeout)
        except Exception:
            proc.kill()
            proc.wait()
            raise

    @classmethod
    def connect_unix(cls, path: str, *, strict: bool = True, timeout: float = 30.0):
        """Connect to clingy.session.serve_unix(app, path)."""
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(path)
        reader = sock.makefile("r", encoding="utf-8", newline="\n")
        writer = sock.makefile("w", encoding="utf-8", newline="\n")

        def close():
            for f in (writer, reader):
                try:
                    f.close()
                except OSError:
                    pass
            sock.close()

        return cls(reader, writer, close=close, strict=strict, timeout=timeout)

    # -- reading ------------------------------------------------------------

    def _read_loop(self) -> None:
        try:
            for line in self._reader:
                line = line.rstrip("\r\n")
                if not line.strip():
                    continue
                try:
                    value = json.loads(line)
                except ValueError:
                    if self.strict:
                        self._queue.put(ProtocolError(f"not JSON on the protocol stream: {line!r}"))
                    continue
                if self.strict:
                    problems = schema_validate(value)
                    if problems:
                        self._queue.put(ProtocolError(f"{line}\n  " + "\n  ".join(problems)))
                        continue
                try:
                    self._queue.put(decode(value))
                except ProtocolError as e:
                    self._queue.put(e)
        except (OSError, ValueError):
            pass
        finally:
            self._queue.put(_CLOSED)

    def _take(self, timeout: Optional[float]) -> Any:
        try:
            item = self._queue.get(timeout=timeout)
        except queue.Empty:
            raise TimeoutError("no message from the session in time") from None
        if item is _CLOSED:
            self._queue.put(_CLOSED)  # stay closed for later readers
            raise EOFError("the session closed its output")
        if isinstance(item, Exception):
            raise item
        self.seen.append(item)
        return item

    def next(self, timeout: Optional[float] = None) -> Any:
        """The next message not yet handed out, whatever request it is about."""
        for key, items in self._backlog.items():
            if items:
                return items.pop(0)
        return self._take(self.timeout if timeout is None else timeout)

    def next_for(self, request_id: Optional[str], timeout: Optional[float] = None) -> Any:
        """The next message about `request_id` (None: session-level ones);
        others are kept for their own readers."""
        backlog = self._backlog.setdefault(request_id, [])
        if backlog:
            return backlog.pop(0)
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        while True:
            message = self._take(max(0.0, deadline - time.monotonic()))
            rid = getattr(message, "request_id", None)
            if rid == request_id:
                return message
            self._backlog.setdefault(rid, []).append(message)

    # -- requests -----------------------------------------------------------

    def send(self, request: Dict[str, Any]) -> None:
        """Send one request as is (dict)."""
        self._writer.write(json.dumps(request) + "\n")
        self._writer.flush()

    def send_raw(self, line: str) -> None:
        """Send a line verbatim (tests of invalid input)."""
        self._writer.write(line + "\n")
        self._writer.flush()

    def invoke(self, argv: Sequence[str], request_id: Optional[str] = None) -> str:
        if request_id is None:
            self._next_id += 1
            request_id = f"r{self._next_id}"
        self.send({"type": "invoke", "id": request_id, "argv": list(argv)})
        return request_id

    def cancel(self, request_id: str) -> None:
        self.send({"type": "cancel", "id": request_id})

    def answer(self, request_id: str, prompt_id: str, value: Any = None) -> None:
        request = {"type": "prompt_response", "id": request_id, "prompt_id": prompt_id}
        if value is not None:
            request["value"] = value
        self.send(request)

    def shutdown(self) -> None:
        self.send({"type": "shutdown"})

    def wait(self, request_id: str, answers: Answer = None, timeout: Optional[float] = None) -> Outcome:
        """Collect `request_id`'s messages until its request_finish, answering
        prompts from `answers`: a function of the Prompt, a dict by prompt
        text (or id), a list in order, or None (defaults)."""
        outcome = Outcome(request_id=request_id, status="", exit_code=-1)
        prompts = 0
        while True:
            message = self.next_for(request_id, timeout)
            _collect(outcome, message)
            if isinstance(message, Prompt):
                self.answer(request_id, message.prompt_id, _answer_for(answers, message, prompts))
                prompts += 1
            elif isinstance(message, RequestFinish):
                outcome.status, outcome.exit_code = message.status, message.exit_code
                return outcome

    def run(self, argv: Sequence[str], answers: Answer = None, timeout: Optional[float] = None) -> Outcome:
        """invoke + wait."""
        return self.wait(self.invoke(argv), answers, timeout)

    # -- closing ------------------------------------------------------------

    def close(self, timeout: Optional[float] = None) -> Optional[int]:
        """Shut down, read to the end (session_closed), and reap the child."""
        try:
            self.shutdown()
        except (OSError, ValueError):
            pass
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        try:
            while True:
                if isinstance(self._take(max(0.0, deadline - time.monotonic())), SessionClosed):
                    break
        except (EOFError, TimeoutError, ProtocolError):
            pass
        code = None
        if self.process is not None:
            try:
                self.process.stdin.close()
            except OSError:
                pass
            code = self.process.wait(timeout=max(1.0, deadline - time.monotonic()))
            self._thread.join(timeout=1.0)
            if not self._thread.is_alive():
                self.process.stdout.close()
        if self._close is not None:
            self._close()
        return code

    def __enter__(self) -> "Session":
        return self

    def __exit__(self, *exc) -> None:
        self.close()


def run_json(
    argv: Sequence[str],
    *,
    cwd=None,
    env=None,
    stdin=subprocess.DEVNULL,
    timeout: Optional[float] = 60.0,
    strict: bool = True,
) -> Outcome:
    """Run a one-shot `--json` command line (pass the flag in argv if the app
    needs it) and collect its events like a session request. exit_code is the
    process's; status comes from invocation_finish."""
    proc = subprocess.run(list(argv), cwd=cwd, env=env, stdin=stdin, capture_output=True, text=True, timeout=timeout)
    outcome = Outcome(request_id=None, status="", exit_code=proc.returncode)
    for line in proc.stdout.splitlines():
        if not line.strip():
            continue
        try:
            value = json.loads(line)
        except ValueError:
            if strict:
                raise ProtocolError(f"not JSON on stdout: {line!r}\nstderr: {proc.stderr}") from None
            continue
        if strict:
            problems = schema_validate(value)
            if problems:
                raise ProtocolError(f"{line}\n  " + "\n  ".join(problems))
        message = decode(value)
        _collect(outcome, message)
        if isinstance(message, InvocationFinish):
            outcome.status = message.status
    return outcome
