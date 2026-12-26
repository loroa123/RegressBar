"""Exercise --test-hook with isolated settings and a controlled test command."""
import json
import os
from pathlib import Path
import shlex
import stat
import subprocess
import tempfile
import time
import unittest

APP = Path(__file__).resolve().parents[1] / "build/RegressBar.app/Contents/MacOS/RegressBar"
BIN = Path(os.environ.get("REGRESSBAR_BIN", APP)).resolve()


class AgentTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if b"--test-hooks enable" not in BIN.read_bytes():
            raise RuntimeError("Build RegressBar with test hook support before running these tests")

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="regressbar test ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.tasks = self.root / "tasks"
        self.config = {"codex": self.root / "codex/hooks.json",
                       "claude": self.root / "claude/settings.json"}
        self.env = dict(os.environ, CODEX_HOME=str(self.root / "codex"),
                        CLAUDE_CONFIG_DIR=str(self.root / "claude"),
                        REGRESSBAR_TASK_DIR=str(self.tasks),
                        PATH=f"{self.root}:/usr/bin:/bin:/usr/sbin:/sbin")
        self.env.pop("REGRESSBAR_TEST_ACTIVE", None)

    def cli(self, *args, stdin="", **kw):
        return subprocess.run([BIN, *args], input=stdin, cwd=self.root, text=True,
                              capture_output=True, timeout=6, env=self.env, **kw)

    def rewrite(self, command, client="codex", **overrides):
        tool = dict(command=command, timeout=1500, description="keep this field")
        event = dict(hook_event_name="PreToolUse", tool_name="Bash", tool_input=tool)
        event.update(overrides)
        response = self.cli("--test-hook", client, stdin=json.dumps(event), check=True)
        output = json.loads(response.stdout or "{}").get("hookSpecificOutput")
        if not output:
            return None
        self.assertEqual(output["hookEventName"], "PreToolUse")
        self.assertEqual(output.get("permissionDecision"), "allow" if client == "codex" else None)
        updated = output["updatedInput"]
        self.assertEqual(updated, dict(tool, command=updated["command"]))
        return updated["command"]

    def test_test_entry_points(self):
        for cmd in ("pytest -q", "python3.12 -m pytest -k 'foo or bar'",
                    "./.venv/bin/python -m unittest discover", "python tests/test_demo.py",
                    "uv run pytest tests", "uv run --no-sync python -m pytest", "go test ./...", "cargo test", "swift test",
                    "node --test", "npm test", "pnpm run test:unit", "npx vitest run",
                    "pnpm exec playwright test", "cd 'test dir' && pytest -q",
                    "PYTHONPATH=. pytest -q"):
            with self.subTest(cmd=cmd):
                rewritten = self.rewrite(cmd)
                self.assertIsNotNone(rewritten)
                self.assertEqual(rewritten.count("--run-test"), 1)
                self.assertIsNone(self.rewrite(rewritten))

    def test_unrelated_and_ambiguous_commands_are_untouched(self):
        for cmd in ("", "echo pytest", "python main.py", "python -c 'import pytest'",
                    "pytest --help", "pytest --version", "python tests/build.py",
                    "git status && pytest", "pytest && echo ok", "cd lib && pytest || echo no",
                    "pytest; whoami", "pytest\npwd", "pytest >log", "pytest | tee log",
                    "pytest $(pwd)", 'pytest "$suite"', "pytest -k 'unfinished", "sudo pytest",
                    "cat tests/test.py", "npm run testdata", "vitest --watch", "testlock run pytest",
                    "pytest &", "pytest # comment", "pytest \x60pwd\x60", "pytest <(echo foo)",
                    "pytest --watch", "pytest --collect-only", "uv run app.py", "python -m mytests"):
            with self.subTest(cmd=cmd):
                self.assertIsNone(self.rewrite(cmd))
        self.assertIsNone(self.rewrite("pytest", hook_event_name="PermissionRequest"))
        self.assertIsNone(self.rewrite("pytest", tool_name="Read"))
        self.assertIsNone(self.rewrite("pytest", tool_input={}))
        self.assertFalse(self.cli("--test-hook", "claude", stdin="{", check=True).stdout)

    def test_merge_disable_and_invalid_config(self):
        for client, path in self.config.items():
            with self.subTest(client=client):
                path.parent.mkdir()
                orig = {"other": True, "hooks": {"PreToolUse": [{"matcher": "Bash",
                        "hooks": [{"type": "command", "command": "echo existing"}]}],
                        "SessionStart": []}}
                path.write_text(json.dumps(orig))
                def action(value):
                    return self.cli("--test-hooks", value, client, check=True).stdout.strip()
                self.assertEqual(action("status"), "disabled")
                action("enable")
                first = path.read_bytes()
                action("enable")
                self.assertEqual(path.read_bytes(), first)
                self.assertEqual(action("status"), "enabled")
                groups = json.loads(first)["hooks"]["PreToolUse"]
                self.assertEqual(len(groups), 2)
                self.assertEqual(groups[-1]["matcher"], "^Bash$")
                hook = groups[-1]["hooks"][0]
                executable, *args = shlex.split(hook["command"])
                self.assertTrue(Path(executable).samefile(BIN))
                self.assertEqual(args, ["--test-hook", client])
                action("disable")
                action("disable")
                self.assertEqual(json.loads(path.read_text()), orig)
                for invalid in ("{", '{"hooks": []}', '{"hooks": {"PreToolUse": 5}}'):
                    path.write_text(invalid)
                    self.assertNotEqual(self.cli("--test-hooks", "enable", client).returncode, 0)
                    self.assertEqual(path.read_text(), invalid)

    def test_known_scheduler_wrapper_is_not_queued_again(self):
        wrapper = self.root / "testlock/bin/pnpm"
        wrapper.parent.mkdir(parents=True)
        wrapper.write_text("#!/bin/sh\nexit 22\n")
        wrapper.chmod(0o700)
        self.env["PATH"] = str(wrapper.parent) + ":" + self.env["PATH"]
        self.assertIsNone(self.rewrite("pnpm test"))
        self.assertIsNone(self.rewrite(shlex.quote(str(wrapper)) + " test"))
        self.assertIsNotNone(self.rewrite("pytest -q"))

    def test_existing_edited_hook_is_not_duplicated_or_removed(self):
        for client, path in self.config.items():
            self.cli("--test-hooks", "enable", client, check=True)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            obj = json.loads(path.read_text())
            obj["hooks"]["PreToolUse"][0]["hooks"][0]["timeout"] = 25
            path.write_text(json.dumps(obj))
            self.assertNotEqual(self.cli("--test-hooks", "enable", client).returncode, 0)
            self.cli("--test-hooks", "disable", client)
            self.assertEqual(json.loads(path.read_text()), obj)

    def test_auto_history_and_fallback(self):
        stub = self.root / "pytest"
        stub.write_text("#!/bin/sh\necho ran >> called\n")
        stub.chmod(0o700)
        for key in ["private-argument", "private-argument", "another"]:
            cmd = self.rewrite("pytest -k " + key)
            subprocess.run(["/bin/sh", "-c", cmd], cwd=self.root, env=self.env,
                           capture_output=True, timeout=6, check=True)
        runs = sorted([json.loads(p.read_text()) for p in self.tasks.glob("*.json")],
                      key=lambda r: r["submitted"])
        self.assertEqual(len(runs), 3)
        self.assertNotIn("private-argument", str(runs))
        self.assertNotIn(str(self.root), str(runs))
        self.assertIsNone(runs[0].get("expected"))
        self.assertAlmostEqual(runs[1]["expected"], runs[0]["ended"] - runs[0]["started"])
        self.assertIsNone(runs[2].get("expected"))
        self.env["REGRESSBAR_TASK_DIR"] = str(stub)  # a file cannot hold a queue
        subprocess.run(["/bin/sh", "-c", cmd], cwd=self.root, env=self.env,
                       capture_output=True, timeout=6, check=True)
        self.assertEqual((self.root / "called").read_text(), "ran\n" * 4)

    def test_command_output_is_forwarded_even_when_large(self):
        r = self.cli("--run-test", "--", "/usr/bin/python3", "-I", "-c",
                     "import sys; sys.stderr.write('E'*150000); sys.stdout.write('O'*150000)", check=True)
        self.assertEqual(r.stdout, "O" * 150000)
        self.assertEqual(r.stderr, "E" * 150000)

    def test_autorun_history_is_bounded_and_leaves_manual_records_alone(self):
        self.cli("--run-test", "--", "/usr/bin/true", check=True)
        manual = next(self.tasks.glob("*.json"))
        sample = json.loads(manual.read_text())
        for i in range(110):
            name = f"00000000-0000-0000-0000-{i:012d}"
            (self.tasks / (name + ".json")).write_text(json.dumps(
                dict(sample, id=name, source="codex", command=[], cwd="", submitted=i)))
        self.cli("--run-test", "--source", "claude", "--", "/usr/bin/true", check=True)
        self.assertTrue(manual.exists())
        self.assertEqual(len(list(self.tasks.glob("*.json"))), 101)

    def test_live_progress_streams_and_privacy(self):
        work = self.root / "test dir"
        work.mkdir()
        stub = self.root / "pytest"
        stub.write_text("""#!/bin/sh
printf '%s\\n' "$EXAMPLE" "$@" >> called
printf 'collected 4 items\\n'
printf '\\033[32mtests/test_demo.py::test_a PAS'
sleep 0.1
printf 'SED\\033[0m [ 25%%]\\n'
printf 'private-stderr\\n' >&2
while ! test -e release; do sleep 0.05; done
printf 'FAILED tests/test_demo.py::test_b[private-param] - private-output\\n1 failed, 3 passed in 1s\\n'
exit 7
""")
        stub.chmod(0o700)
        command = "cd 'test dir' && EXAMPLE=kept pytest -k 'two words' --key private-argument"
        updated = self.rewrite(command, "claude")
        self.assertIsNotNone(updated)
        live = self.tasks / "live/current.json"
        proc = subprocess.Popen(["/bin/sh", "-c", updated], cwd=self.root, env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            deadline = time.monotonic() + 5
            progress = {}
            while time.monotonic() < deadline and proc.poll() is None:
                if live.exists():
                    progress = json.loads(live.read_bytes())["progress"]
                    if progress.get("percent") == 25:
                        break
                time.sleep(0.02)
            self.assertIsNone(proc.poll())
            self.assertEqual(progress["completed"], 1)
            self.assertEqual(progress["total"], 4)
            self.assertEqual(progress["percent"], 25)
            self.assertEqual(stat.S_IMODE(live.stat().st_mode), 0o600)
            self.assertNotIn("private-", live.read_text())
        finally:
            (work / "release").touch()
            out, err = proc.communicate(timeout=5)
        self.assertEqual(proc.returncode, 7)
        self.assertEqual((work / "called").read_text().splitlines(),
                         ["kept", "-k", "two words", "--key", "private-argument"])
        self.assertEqual(err, b"private-stderr\n")
        self.assertIn(b"\x1b[32m", out)
        self.assertIn(b"private-output", out)
        self.assertFalse(live.exists())
        files = list(self.tasks.glob("*.json"))
        self.assertEqual(len(files), 1)
        row = json.loads(files[0].read_text())
        self.assertEqual(row["source"], "claude")
        self.assertEqual(row["state"], "failed")
        self.assertEqual(row["exitCode"], 7)
        self.assertIn("test_b", str(row["failures"]))
        self.assertIn("3 passed", row["counts"])
        self.assertNotIn("private-", str(row))
        self.assertNotIn(str(work), str(row))

    def test_nested_entry_runs_once(self):
        r = self.cli("--run-test", "--", str(BIN), "--run-test", "--", "/bin/echo", "nested", check=True)
        self.assertEqual(r.stdout, "nested\n")
        self.assertEqual(len(list(self.tasks.glob("*.json"))), 1)

    def test_real_unittest_and_manual_job_share_one_queue(self):
        (self.root / "test_real.py").write_text("""
import time
import unittest
from pathlib import Path
class Demo(unittest.TestCase):
    def test_a(self):
        pass
    def test_b(self):
        end = time.monotonic() + 7
        while not Path("release").exists() and time.monotonic() < end:
            time.sleep(0.03)
        Path("finished").touch()
        self.fail("private-message")
""")
        self.cli("--test-hooks", "enable", "codex", check=True)
        hook = json.loads(self.config["codex"].read_text())["hooks"]["PreToolUse"][0]["hooks"][0]
        payload = dict(hook_event_name="PreToolUse", tool_name="Bash",
                       tool_input={"command": "/usr/bin/python3 -m unittest"})
        result = subprocess.run(["/bin/sh", "-c", hook["command"]], cwd=self.root, env=self.env,
                                input=json.dumps(payload), text=True, capture_output=True, check=True, timeout=5)
        cmd = json.loads(result.stdout)["hookSpecificOutput"]["updatedInput"]["command"]
        first = subprocess.Popen(["/bin/sh", "-c", cmd], cwd=self.root, env=self.env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        second = None
        live = self.tasks / "live/current.json"
        try:
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and first.poll() is None:
                if live.exists() and json.loads(live.read_text())["progress"]["completed"] == 1:
                    break
                time.sleep(0.02)
            self.assertIsNone(first.poll())
            running = json.loads(live.read_text())
            self.assertEqual(running["progress"], {"completed": 1})
            second = subprocess.Popen([BIN, "--run-test", "--", "/bin/test", "-f", "finished"],
                                      cwd=self.root, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            while time.monotonic() < deadline and second.poll() is None:
                rows = [json.loads(p.read_text()) for p in self.tasks.glob("*.json")]
                if any(r["state"] == "queued" and r["pid"] == second.pid for r in rows):
                    break
                time.sleep(0.02)
            else:
                self.fail("Manual job never entered the queue")
            self.assertEqual(json.loads(live.read_text())["id"], running["id"])
        finally:
            (self.root / "release").touch()
            _, errors = first.communicate(timeout=6)
            if second:
                second.communicate(timeout=6)
        self.assertEqual(first.returncode, 1)
        self.assertIn(b"private-message", errors)
        self.assertEqual(second.returncode, 0)
        self.assertFalse(live.exists())
        job = json.loads((self.tasks / (running["id"] + ".json")).read_text())
        self.assertEqual(job["counts"], "2 tests, 1 failed")
        self.assertEqual(job["failures"], ["test_b"])
        self.assertNotIn("private-message", str(job))

    def test_unrecognized_output_never_invents_progress(self):
        self.cli("--run-test", "--", "/bin/echo", "building [ 50%]", check=True)
        row = json.loads(next(self.tasks.glob("*.json")).read_text())
        self.assertIsNone(row.get("progress", {}).get("percent"))
        self.assertIsNone(row.get("progress", {}).get("total"))


if __name__ == "__main__":
    unittest.main()
