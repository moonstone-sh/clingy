#!/usr/bin/env python3
"""clingy.session over a real pipe, once per available interpreter.

The flavored clingy.session_io decides whether a cancel reaches a running
command: LuaJIT (POSIX) polls stdin between events, so the command stops
early as interrupted; plain Lua has no non-blocking read, so the command
runs to the end and the late cancel is reported as matching nothing.

Run from the project root: moon exec -- python3 tests/session_pipe.py
"""
import json
import shutil
import subprocess
import sys
import time

SHARE = "./.moonstone/env/share/lua/5.4"
failures = []


def check(cond, what):
    print(("  ok    " if cond else "  FAIL  ") + what)
    if not cond:
        failures.append(what)


def run(interpreter, expect_poll):
    print(f"-- {interpreter}")
    proc = subprocess.Popen(
        [interpreter, "tests/fixtures/session_app.lua", SHARE],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1,
    )

    def send(**request):
        proc.stdin.write(json.dumps(request) + "\n")
        proc.stdin.flush()

    def until(predicate):
        seen = []
        while True:
            line = proc.stdout.readline()
            if not line:
                raise EOFError(proc.stderr.read())
            message = json.loads(line)
            seen.append(message)
            if predicate(message):
                return message, seen

    until(lambda m: m["type"] == "session_ready")
    send(type="invoke", id="w", argv=["work"])
    until(lambda m: m["type"] == "log")
    started = time.monotonic()
    send(type="cancel", id="w")
    finish, seen = until(lambda m: m["type"] == "request_finish")
    elapsed = time.monotonic() - started
    ticks = 1 + sum(1 for m in seen if m["type"] == "log")

    if expect_poll:
        check(finish["status"] == "interrupted" and finish["exit_code"] == 130, "running command is interrupted")
        check(ticks < 200 and elapsed < 1.0, f"stopped early ({ticks} ticks, {elapsed:.2f}s)")
    else:
        check(finish["status"] == "ok" and ticks == 200, "without poll the command runs to the end")
        late, _ = until(lambda m: m["type"] == "diagnostic")
        check("no running or queued request" in late["message"], "the late cancel is reported")

    proc.stdin.close()
    until(lambda m: m["type"] == "session_closed")
    check(proc.wait(timeout=10) == 0, "exits 0 on EOF")
    stderr = proc.stderr.read()
    check(("poll: yes" in stderr) == expect_poll, "flavor selected: poll " + ("yes" if expect_poll else "no"))


def main():
    ran = 0
    for interpreter, expect_poll in (("lua", False), ("luajit", True)):
        if shutil.which(interpreter):
            run(interpreter, expect_poll)
            ran += 1
        else:
            print(f"-- {interpreter}: not on PATH, skipped")
    check(ran > 0, "at least one interpreter ran")
    print(f"\nsession pipe: {'all checks passed' if not failures else str(len(failures)) + ' failed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
