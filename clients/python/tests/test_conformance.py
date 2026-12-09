"""The Python client against a real Clingy session over pipes (and a Unix
socket), under every installed Lua interpreter.

Run from the Clingy checkout (after `moon sync`):
    python3 -m unittest discover -s clients/python/tests -t clients/python
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SHARE = "./.moonstone/env/share/lua/5.4"

import clingy_client as cc  # noqa: E402
from clingy_client import messages as m  # noqa: E402

INTERPRETERS = [i for i in os.environ.get("CLINGY_LUA", "lua luajit").split() if shutil.which(i)]


def fixture(interpreter, *mode):
    return [interpreter, "tests/fixtures/conformance_app.lua", SHARE, *mode]


def session(interpreter):
    return cc.Session.spawn(fixture(interpreter, "stdio"), cwd=ROOT, stderr=subprocess.DEVNULL)


class Conformance(unittest.TestCase):
    def setUp(self):
        self.assertTrue(INTERPRETERS, "no Lua interpreter on PATH")

    def test_every_event_type_is_typed_and_valid(self):
        for interp in INTERPRETERS:
            with self.subTest(interp), session(interp) as s:
                for argv in (["everything"], ["fail-with-data"], ["boom"], ["--nope"], ["group", "sub", "leaf", "a"], ["nap"]):
                    s.run(argv)
                s.run(["ask"])  # prompts
                seen_events = {type(x).TYPE for x in s.seen if getattr(x, "PROTOCOL", None) == m.EVENTS_PROTOCOL}
                self.assertEqual(seen_events, set(m.EVENT_TYPES))
                self.assertFalse([x for x in s.seen if isinstance(x, cc.UnknownMessage)])

    def test_outcomes(self):
        for interp in INTERPRETERS:
            with self.subTest(interp), session(interp) as s:
                self.assertEqual(s.ready.app_name, "conformance")
                self.assertEqual(s.ready.transport, "stdio")
                leaf = next(c for c in s.ready.commands if c.path == ["group", "sub", "leaf"])
                self.assertIsInstance(leaf, m.Command)
                self.assertEqual(leaf.declarations[0].choices, ["a", "b"])

                out = s.run(["everything", "--label", "hi"])
                self.assertTrue(out.ok)
                self.assertEqual(out.result, {"label": "hi", "nested": {"list": [1, 2, 3]}})
                self.assertEqual(out.of(m.ProcessOutput)[0].data, "\x1b[1mbold\x1b[0m\t\x01")
                self.assertEqual(out.of(m.InvocationStart)[0].command_path, ["everything"])
                self.assertEqual([e.sequence for e in out.events], list(range(1, len(out.events) + 1)))

                failed = s.run(["fail-with-data"])
                self.assertEqual((failed.status, failed.exit_code), ("failed", 3))
                self.assertEqual(failed.results, [{"diff": ["a", "b"]}])
                self.assertEqual(failed.diagnostics, ["verification failed"])

                usage = s.run(["--nope"])
                self.assertEqual([type(e).TYPE for e in usage.events], ["invocation_start", "diagnostic", "invocation_finish"])
                self.assertEqual(usage.diagnostics, ["Unknown option or flag '--nope' for command 'root'"])
                self.assertIsNone(usage.of(m.InvocationStart)[0].command_path)

                nested = s.run(["group", "sub", "leaf", "b"])
                start = nested.of(m.InvocationStart)[0]
                self.assertEqual((start.target_command, start.command_path), ("leaf", ["group", "sub", "leaf"]))

                nap = s.run(["nap"]).of(m.SpanEnd)[0].duration_ms
                if "jit" in interp:
                    self.assertTrue(40 <= nap < 2000, nap)
                else:
                    self.assertEqual(nap % 1000, 0)

    def test_prompts(self):
        for interp in INTERPRETERS:
            with self.subTest(interp), session(interp) as s:
                out = s.run(["ask"], answers={"Sure?": True, "Name?": "Ada"})
                self.assertEqual(out.result, {"sure": True, "name": "Ada"})
                prompts = out.of(m.Prompt)
                self.assertEqual([p.prompt_type for p in prompts], ["confirm", "text"])
                self.assertEqual(prompts[1].default, "anon")
                self.assertEqual(s.run(["ask"]).result, {"sure": False, "name": "anon"})
                self.assertEqual(s.run(["ask"], answers=[True, "Linus"]).result, {"sure": True, "name": "Linus"})

    def test_invalid_requests_and_multiplexing(self):
        for interp in INTERPRETERS:
            with self.subTest(interp), session(interp) as s:
                a = s.invoke(["group", "sub", "leaf", "a"])
                b = s.invoke(["group", "sub", "leaf", "b"])
                self.assertEqual(s.wait(b).result, {"word": "b"})
                self.assertEqual(s.wait(a).result, {"word": "a"})

                s.send_raw("{not json")
                diag = s.next_for(None)
                self.assertIsInstance(diag, m.SessionDiagnostic)
                self.assertIn("invalid JSON", diag.message)

                s.send({"type": "invoke", "id": "bad"})
                bad = s.wait("bad")
                self.assertEqual((bad.status, bad.exit_code), ("failed", 1))
                self.assertTrue(bad.diagnostics and "argv" in bad.diagnostics[0], bad.diagnostics)

                s.cancel("nobody")
                self.assertEqual(s.next_for("nobody").message, "no running or queued request with id nobody")

    def test_cancel(self):
        for interp in INTERPRETERS:
            with self.subTest(interp), session(interp) as s:
                rid = s.invoke(["slow"])
                self.assertIsInstance(s.next_for(rid), m.InvocationStart)
                s.next_for(rid)  # first tick
                started = time.monotonic()
                s.cancel(rid)
                out = s.wait(rid)
                if "jit" in interp:
                    self.assertEqual((out.status, out.exit_code), ("interrupted", 130))
                    self.assertLess(time.monotonic() - started, 1.0)
                else:
                    self.assertEqual(out.status, "ok")  # no poll on plain Lua

    def test_run_json(self):
        for interp in INTERPRETERS:
            with self.subTest(interp):
                out = cc.run_json(fixture(interp, "run", "fail-with-data"), cwd=ROOT)
                self.assertEqual((out.status, out.exit_code), ("failed", 3))
                self.assertEqual(out.result, {"diff": ["a", "b"]})
                self.assertEqual(out.diagnostics, ["verification failed"])

    def test_unix_socket(self):
        luajit = next((i for i in INTERPRETERS if "jit" in i), None)
        if not luajit:
            self.skipTest("no luajit")
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "s.sock")
            server = subprocess.Popen(fixture(luajit, "unix", path, "3"), cwd=ROOT, stderr=subprocess.DEVNULL)
            try:
                deadline = time.monotonic() + 10
                while not os.path.exists(path):
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(0.02)
                self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
                for word in ("a", "b"):
                    with cc.Session.connect_unix(path) as s:
                        self.assertEqual(s.ready.transport, "unix")
                        self.assertEqual(s.run(["group", "sub", "leaf", word]).result, {"word": word})
                # The third connection: the Lua client (clingy.client) over the same socket.
                lua = subprocess.run([luajit, "tests/fixtures/lua_client.lua", SHARE, path], cwd=ROOT,
                                     capture_output=True, text=True, timeout=20)
                self.assertEqual(lua.returncode, 0, lua.stderr)
                got = json.loads(lua.stdout)
                self.assertEqual(got["transport"], "unix")
                self.assertEqual(got["leaf"], {"word": "a"})
                self.assertEqual(got["ask"], {"sure": True, "name": "Lua"})
                self.assertEqual(got["ask_events"][0], "invocation_start")
                self.assertEqual(got["ask_events"][-1], "invocation_finish")
                self.assertEqual(got["failed"], {"status": "failed", "exit_code": 3, "result": {"diff": ["a", "b"]},
                                                 "diagnostics": ["verification failed"]})
                self.assertEqual(server.wait(timeout=10), 0)
                self.assertFalse(os.path.exists(path))
            finally:
                server.kill()


class Schema(unittest.TestCase):
    def test_validator_catches_what_a_hand_parser_would_miss(self):
        good = {"protocol": "clingy.events.v1", "type": "diagnostic", "invocation_id": "i", "sequence": 1,
                "timestamp": 1, "message": "no"}
        self.assertEqual(cc.validate(good), [])
        self.assertTrue(cc.validate({**good, "message": 3}))
        self.assertTrue(cc.validate({**good, "sequence": 0}))
        del good["message"]
        self.assertTrue(cc.validate(good))
        self.assertEqual(cc.validate({"type": "invoke", "id": "x", "argv": []}), [])
        self.assertTrue(cc.validate({"type": "invoke", "id": "", "argv": []}))

    def test_unknown_types_and_fields_are_tolerated(self):
        future = {"protocol": "clingy.events.v1", "type": "teleport", "invocation_id": "i", "sequence": 1, "timestamp": 1}
        self.assertIsInstance(cc.decode(future), cc.UnknownMessage)
        log = cc.decode(json.dumps({"protocol": "clingy.events.v1", "type": "log", "invocation_id": "i", "sequence": 1,
                                    "timestamp": 1, "level": "info", "message": "x", "new_field": 1}))
        self.assertIsInstance(log, m.Log)
        self.assertEqual(log.raw["new_field"], 1)

    def test_both_diagnostics_are_distinct_types(self):
        event = cc.decode({"protocol": "clingy.events.v1", "type": "diagnostic", "invocation_id": "i", "sequence": 1,
                           "timestamp": 1, "message": "e"})
        session = cc.decode({"protocol": "clingy.session.v1", "type": "diagnostic", "session_sequence": 1,
                             "timestamp": 1, "message": "s"})
        self.assertIsInstance(event, m.Diagnostic)
        self.assertIsInstance(session, m.SessionDiagnostic)


if __name__ == "__main__":
    unittest.main()
