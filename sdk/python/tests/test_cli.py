import io
import json
import os
import subprocess
import sys
import unittest

from fleet import introspect, run
from fleet._tool import ToolSpec, parse_duration, tool

FIXTURES = os.path.join(os.path.dirname(__file__), "fixtures")
SAMPLE = os.path.join(FIXTURES, "sample_script.py")
BAD = os.path.join(FIXTURES, "bad_script.py")
SDK_ROOT = os.path.dirname(os.path.dirname(__file__))


class ToolDecoratorTest(unittest.TestCase):
    def test_bare_and_configured(self):
        @tool
        def a(x: int) -> int:
            return x

        @tool(timeout="2m", credentials=["aws"], name="bee")
        def b(x: int) -> int:
            return x

        self.assertEqual(a.__fleet_tool__, ToolSpec())
        self.assertEqual(b.__fleet_tool__, ToolSpec(timeout="2m", credentials=("aws",), name="bee"))
        self.assertEqual(a(1), 1)

    def test_invalid_timeout_and_target(self):
        with self.assertRaises(ValueError):
            tool(timeout="soon")
        with self.assertRaises(TypeError):
            tool(42)

    def test_parse_duration(self):
        self.assertEqual(parse_duration("500ms"), 0.5)
        self.assertEqual(parse_duration("30s"), 30)
        self.assertEqual(parse_duration("2m"), 120)
        self.assertEqual(parse_duration("1h"), 3600)


class IntrospectTest(unittest.TestCase):
    def test_manifest_shape(self):
        entries = introspect.introspect(SAMPLE)
        by_name = {e["name"]: e for e in entries}
        self.assertEqual(set(by_name), {"crash_signature", "tags", "maybe", "boom"})
        crash = by_name["crash_signature"]
        self.assertEqual(crash["description"], "Classify a container crash from its last log lines.")
        self.assertEqual(crash["timeout"], "30s")
        self.assertEqual(crash["credentials"], ["loki"])
        self.assertEqual(crash["input_schema"]["required"], ["logs"])
        self.assertEqual(crash["input_schema"]["properties"]["max_frames"], {"type": "integer", "default": 20})
        self.assertNotIn("timeout", by_name["tags"])
        self.assertNotIn("credentials", by_name["tags"])
        self.assertEqual(by_name["tags"]["input_schema"]["properties"]["mode"], {"enum": ["a", "b"], "default": "a"})
        self.assertEqual(by_name["maybe"]["input_schema"]["required"], ["x"])

    def test_main_prints_json(self):
        out = io.StringIO()
        self.assertEqual(introspect.main([SAMPLE], stdout=out), 0)
        self.assertEqual(len(json.loads(out.getvalue())), 4)

    def test_main_reports_errors_as_json(self):
        out = io.StringIO()
        self.assertEqual(introspect.main([BAD], stdout=out), 1)
        self.assertIn("SchemaError", json.loads(out.getvalue())["error"])
        self.assertEqual(introspect.main([], stdout=out), 2)

    def test_loader_does_not_expose_script_dir(self):
        self.assertNotIn(FIXTURES, sys.path)
        introspect.introspect(SAMPLE)
        self.assertNotIn(FIXTURES, sys.path)
        with self.assertRaises(ImportError):
            introspect.introspect(os.path.join(FIXTURES, "missing.py"))

    def test_subprocess_cli(self):
        env = {**os.environ, "PYTHONPATH": SDK_ROOT}
        proc = subprocess.run(
            [sys.executable, "-P", "-s", "-m", "fleet.introspect", SAMPLE],
            capture_output=True, text=True, env=env, check=False, cwd=SDK_ROOT,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)[0]["name"], "crash_signature")


class RunTest(unittest.TestCase):
    def test_run_returns_result(self):
        self.assertEqual(run.run(SAMPLE, "crash_signature", {"logs": "OOMKilled"}), {"kind": "oom", "frames": 20})
        self.assertEqual(run.run(SAMPLE, "maybe", {"x": None}), "None-None-1-False")

    def test_run_unknown_tool(self):
        with self.assertRaises(LookupError):
            run.run(SAMPLE, "nope", {})
        with self.assertRaises(TypeError):
            run.run(SAMPLE, "boom", [])

    def test_main_json_in_out(self):
        out = io.StringIO()
        code = run.main([SAMPLE, "tags"], stdin=io.StringIO('{"names": ["a"], "weights": {"a": 1.5}}'), stdout=out)
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out.getvalue()), ["a:1.5:a"])

    def test_main_empty_stdin_means_no_args(self):
        out = io.StringIO()
        self.assertEqual(run.main([SAMPLE, "boom"], stdin=io.StringIO(""), stdout=out), 1)
        self.assertIn("TypeError", json.loads(out.getvalue())["error"])

    def test_main_errors(self):
        out = io.StringIO()
        self.assertEqual(run.main([SAMPLE, "boom"], stdin=io.StringIO('{"message": "bang"}'), stdout=out), 1)
        self.assertEqual(json.loads(out.getvalue()), {"error": "RuntimeError: bang"})
        self.assertEqual(run.main([SAMPLE], stdin=io.StringIO(""), stdout=out), 2)

    def test_subprocess_cli(self):
        env = {**os.environ, "PYTHONPATH": SDK_ROOT}
        proc = subprocess.run(
            [sys.executable, "-P", "-s", "-m", "fleet.run", SAMPLE, "crash_signature"],
            input='{"logs": "fine"}', capture_output=True, text=True, env=env, check=False, cwd=SDK_ROOT,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout), {"kind": "unknown", "frames": 20})


if __name__ == "__main__":
    unittest.main()
