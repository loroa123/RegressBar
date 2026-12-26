"""Exercise the built CLI in a private queue. Run with python3 scripts/test-task-runner.py."""
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest


APP = Path(__file__).resolve().parents[1] / "build/RegressBar.app/Contents/MacOS/RegressBar"
RUNNER = Path(os.environ.get("REGRESSBAR_BIN", APP)).resolve()


class TaskRunnerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        binary = RUNNER.read_bytes()
        if b"--run-test -- COMMAND" not in binary or b"--record-script" not in binary:
            raise RuntimeError("Build RegressBar with --run-test and --record-script before running these tests")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.cwd = Path(temp.name)
        self.tasks = self.cwd / "tasks"

    def start(self, *args, mode="--run-test"):
        proc = subprocess.Popen(
            [RUNNER, mode, "--", *args], cwd=self.cwd, start_new_session=True,
            env=dict(os.environ, REGRESSBAR_TASK_DIR=str(self.tasks)),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        self.addCleanup(self.finish, proc)
        return proc

    def finish(self, proc):
        if proc.poll() is None:
            proc.terminate()
        proc.communicate(timeout=8)

    def record(self, proc, state=None):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            for path in self.tasks.glob("*.json"):
                try:
                    row = json.loads(path.read_text())
                except (FileNotFoundError, json.JSONDecodeError):
                    continue  # An atomic write may still be renaming a temporary file.
                if row["pid"] == proc.pid and (state is None or row["state"] == state):
                    return row
            time.sleep(0.02)
        self.fail(f"Task {proc.pid} never reached {state}")

    def test_script_records_are_private_and_do_not_queue(self):
        file = self.cwd / "report.py"
        file.write_text("import sys\nprint(sys.argv[1])\nprint('FAILED sensitive', file=sys.stderr)\nsys.exit(4)\n")
        test = self.start("/bin/sleep", "6")
        running = self.record(test, "running")
        live = self.tasks / "live/current.json"
        script = self.start(sys.executable, "-u", str(file), "private-argument", mode="--record-script")
        stdout, stderr = script.communicate(timeout=4)
        self.assertEqual((script.returncode, stdout, stderr), (4, b"private-argument\n", b"FAILED sensitive\n"))
        self.assertIsNone(test.poll())
        self.assertEqual(json.loads(live.read_bytes())["id"], running["id"])
        record = self.record(script, "failed")
        self.assertEqual(record["title"], "report.py")
        self.assertEqual(record["exitCode"], 4)
        self.assertEqual(record["command"], [])
        self.assertEqual(record["cwd"], "")
        self.assertEqual(record["failures"], [])
        self.assertNotIn("private-argument", json.dumps(record))
        self.assertNotIn("sensitive", json.dumps(record))

    def test_script_entry_point_rejects_other_commands(self):
        for args in (("/usr/bin/touch", "trap.py"), ("python3", "-c", "exit(9)", "trap.py"),
                     ("python3", "-m", "example", "trap.py")):
            command = self.start(*args, mode="--record-script")
            self.assertEqual(command.wait(timeout=4), 2)
        self.assertFalse(self.tasks.exists())
        self.assertFalse((self.cwd / "trap.py").exists())

    def test_queue_and_result(self):
        command = [sys.executable, "-I", "-c", "import time; time.sleep(0.8)"]
        first = self.start(*command)
        self.assertIsNone(self.record(first, "running").get("expected"))
        second = self.start("/bin/sh", "-c", "echo 'FAILED case::example'; echo '1 failed in 0.2s'; exit 7")
        self.assertFalse(self.record(second, "queued").get("started"))
        first.communicate(timeout=8)
        output, _ = second.communicate(timeout=8)
        self.assertEqual(second.returncode, 7)
        self.assertIn(b"FAILED case::example", output)
        success, failure = self.record(first), self.record(second)
        self.assertEqual(success["state"], "ok")
        self.assertLessEqual(success["ended"], failure["started"])
        self.assertEqual(failure["state"], "failed")
        self.assertEqual(failure["failures"], ["FAILED case::example"])
        self.assertEqual(failure["counts"], "1 failed in 0.2s")
        repeat = self.start(*command)
        repeat.communicate(timeout=8)
        self.assertAlmostEqual(self.record(repeat)["expected"], success["ended"] - success["started"])

    def test_interrupt_keeps_lock_through_child_cleanup(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=sig), tempfile.TemporaryDirectory(dir=self.cwd) as work:
                folder = Path(work)
                # The child delays cleanup so an early lock release is visible to the next job.
                first = self.start("/bin/sh", "-c", """
                    cd "$1" || exit 1
                    trap 'sleep 0.2; touch cleaned; exit 0' INT TERM
                    touch ready
                    sleep 3
                """, "test", work)
                deadline = time.monotonic() + 5
                while not (folder / "ready").exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue((folder / "ready").exists())
                second = self.start("/bin/test", "-f", str(folder / "cleaned"))
                self.record(second, "queued")
                os.killpg(first.pid, sig)
                first.communicate(timeout=8)
                second.communicate(timeout=8)
                self.assertEqual(second.returncode, 0, "next test ran before child cleanup")
                self.assertEqual(first.returncode, 128 + sig)
                interrupted = self.record(first)
                self.assertEqual(interrupted["state"], "interrupted")
                self.assertEqual(interrupted["exitCode"], 128 + sig)
                self.assertLessEqual(interrupted["ended"], self.record(second)["started"])

    def test_closed_output_does_not_release_lock(self):
        first = self.start("/bin/sh", "-c", "sleep 0.4; echo progress; sleep 0.4; touch complete")
        first.stdout.close()  # A downstream command such as head exited early.
        self.record(first, "running")
        second = self.start("/bin/test", "-f", "complete")
        self.record(second, "queued")
        self.assertEqual(first.wait(timeout=8), 0)
        self.assertEqual(second.wait(timeout=8), 0)
        self.assertEqual(self.record(first)["state"], "ok")

    def test_history_in_linked_directory(self):
        target = self.cwd / "records"
        target.mkdir(mode=0o700)
        self.tasks.symlink_to(target, target_is_directory=True)
        first = self.start("/usr/bin/true")
        self.assertEqual(first.wait(timeout=8), 0)
        repeat = self.start("/usr/bin/true")
        self.assertEqual(repeat.wait(timeout=8), 0)
        self.assertIsNotNone(self.record(repeat).get("expected"))

    def test_private_records_preserve_child_umask(self):
        mask = os.umask(0o022)
        try:
            proc = self.start("/usr/bin/touch", "child")
        finally:
            os.umask(mask)
        self.assertEqual(proc.wait(timeout=8), 0)
        self.assertEqual(stat.S_IMODE(self.tasks.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE((self.cwd / "child").stat().st_mode), 0o644)
        self.assertEqual(self.record(proc)["state"], "ok")
        for path in self.tasks.iterdir():
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o700 if path.is_dir() else 0o600)


if __name__ == "__main__":
    unittest.main()
