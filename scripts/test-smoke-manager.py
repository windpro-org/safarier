"""Exercise the package checker with short-lived stand-ins, without touching a user's manager."""
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("smoke-test-package.py")
smoke = runpy.run_path(str(SCRIPT))

# The lifetime limit is a last resort if the checker itself regresses.
MANAGER = """#!/usr/bin/env python3
import fcntl, os, signal, time
from pathlib import Path
mode = os.environ.get("FIXTURE_MODE")
if mode == "exit":
    raise SystemExit(9)
if mode == "stubborn":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
home = Path(os.environ["SAFARIER_HOME"])
assert not any(k.startswith("SAFARIER_") and k != "SAFARIER_HOME" for k in os.environ)
locks = home / "locks"
locks.mkdir()
with (locks / "manager.lock").open("w") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    pid = str(os.getpid())
    lock.write(pid)
    lock.flush()
    (locks / "manager.ready").write_text("0" if mode == "wrong-pid" else pid)
    marker = Path(__file__).parent / "started"
    marker.with_suffix(".tmp").write_text(str(home))
    marker.with_suffix(".tmp").replace(marker)
    time.sleep(12)
"""


class ManagerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.bundle = self.root / "Test App.app"
        binary = self.bundle / "Contents/MacOS/Safarier"
        binary.parent.mkdir(parents=True)
        binary.write_text(MANAGER)
        binary.chmod(0o700)
        self.started = binary.parent / "started"
        self.home = self.root / "test home"
        with patch.dict(os.environ, SAFARIER_HOME="/invalid", SAFARIER_RUNNER="old", SAFARIER_MANAGED_ID="old"):
            self.app = smoke["App"](self.bundle, str(self.home))

    def check_stopped(self, mode):
        self.app.environment["FIXTURE_MODE"] = mode
        try:
            smoke["manager"](self.app, duration=2, grace=1)
        finally:
            self.assertIsNone(smoke["manager_owner"](self.home))
            if mode != "exit":
                pid = int((self.home / "locks/manager.lock").read_text())
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)

    def test_reaps_ready_child_and_ignores_stale_lock_file(self):
        self.check_stopped("ready")

    def test_early_exit_is_a_failure(self):
        with self.assertRaisesRegex(smoke["Failure"], "exited with 9"):
            self.check_stopped("exit")

    def test_mismatched_ready_pid_still_reaps_child(self):
        with self.assertRaisesRegex(smoke["Failure"], "did not become ready"):
            self.check_stopped("wrong-pid")

    def test_unresponsive_child_is_killed_and_reported(self):
        with self.assertRaisesRegex(smoke["Failure"], "had to be killed"):
            self.check_stopped("stubborn")

    def test_cancellation_reaps_child_before_removing_home(self):
        for number in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM):
            with self.subTest(number=number):
                self.started.unlink(missing_ok=True)
                with subprocess.Popen([sys.executable, "-B", SCRIPT, "--manager", self.bundle]) as check:
                    try:
                        deadline = time.monotonic() + 5
                        while not self.started.exists() and check.poll() is None and time.monotonic() < deadline:
                            time.sleep(0.02)
                        home = Path(self.started.read_text())
                        pid = int(smoke["manager_owner"](home))
                        check.send_signal(number)
                        self.assertEqual(check.wait(timeout=5), 128 + number)
                        self.assertFalse(home.exists())
                        with self.assertRaises(ProcessLookupError):
                            os.kill(pid, 0)
                    finally:
                        if check.poll() is None:
                            check.terminate()


if __name__ == "__main__":
    unittest.main()
