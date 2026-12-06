"""Scripts/sweep-test-defaults.sh の試験（一時のフォルダだけを使い、本物の ~/Library/Preferences には触れない）。

確かめること: 接頭辞 `stacknest-test.` の plist だけを名前で消し、ほかは残す・消した数と残った数を 1 行で出す・
既定の間隔で「10 s 続けて現れない」まで待って終わる・消しても現れ続けるものは上限で止めて、
上限に達したときはその瞬間に残りが 0 でも「収まらなかった」と出して終了コード 1。
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path

sys.dont_write_bytecode = True

SCRIPT = Path(__file__).resolve().parents[1] / "sweep-test-defaults.sh"


class SweepTestDefaultsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="sweep-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.env = dict(os.environ)
        self.env["STACKNEST_PREFS_DIR"] = str(self.tmp)
        # Never let a stray override from the caller's shell change the timings under test.
        for k in ("STACKNEST_SWEEP_INTERVAL", "STACKNEST_SWEEP_QUIET", "STACKNEST_SWEEP_LIMIT"):
            self.env.pop(k, None)

    def touch(self, name):
        (self.tmp / name).write_text("<plist/>")

    def run_sweep(self, **extra):
        env = dict(self.env, **extra)
        return subprocess.run([str(SCRIPT)], env=env, capture_output=True, text=True, timeout=120)

    def test_deletes_only_prefixed_plists_with_default_timings(self):
        a = f"stacknest-test.a.{uuid.uuid4()}.plist"
        b = f"stacknest-test.b.{uuid.uuid4()}.plist"
        for name in (a, b, "com.example.keep.plist", "stacknest-testX.plist"):
            self.touch(name)
        start = time.monotonic()
        r = self.run_sweep()
        elapsed = time.monotonic() - start
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse((self.tmp / a).exists())
        self.assertFalse((self.tmp / b).exists())
        self.assertTrue((self.tmp / "com.example.keep.plist").exists())
        self.assertTrue((self.tmp / "stacknest-testX.plist").exists())
        self.assertIn("deleted 2", r.stdout)
        self.assertIn("remaining 0", r.stdout)
        # Default quiet period is 10 s with no new files; the limit is 60 s.
        self.assertGreaterEqual(elapsed, 9.5)
        self.assertLess(elapsed, 30)

    def test_keeps_sweeping_while_files_reappear(self):
        # A writer recreates the file for ~2 s, then stops; the sweep must catch the late copies.
        name = f"stacknest-test.late.{uuid.uuid4()}.plist"
        self.touch(name)
        writer = subprocess.Popen(
            ["/bin/sh", "-c", f'for i in 1 2 3 4; do sleep 0.5; : > "{self.tmp / name}"; done'])
        self.addCleanup(writer.wait)
        r = self.run_sweep(STACKNEST_SWEEP_INTERVAL="0.2", STACKNEST_SWEEP_QUIET="1", STACKNEST_SWEEP_LIMIT="20")
        writer.wait()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse((self.tmp / name).exists())
        self.assertIn("remaining 0", r.stdout)
        self.assertNotIn("deleted 1,", r.stdout)  # more than the first copy was deleted

    def test_stops_at_limit_and_fails_when_files_keep_coming(self):
        # A slow writer (every 0.7 s) keeps write-back going past the limit, so the folder is often empty at
        # the instant the limit is hit. Reaching the limit must still fail and say it did not settle.
        name = f"stacknest-test.stuck.{uuid.uuid4()}.plist"
        self.touch(name)
        writer = subprocess.Popen(
            ["/bin/sh", "-c", f'while :; do sleep 0.7; : > "{self.tmp / name}"; done'])
        self.addCleanup(writer.wait)
        self.addCleanup(writer.kill)
        start = time.monotonic()
        r = self.run_sweep(STACKNEST_SWEEP_INTERVAL="0.2", STACKNEST_SWEEP_QUIET="5", STACKNEST_SWEEP_LIMIT="2")
        elapsed = time.monotonic() - start
        writer.kill()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertLess(elapsed, 5)
        self.assertIn("not settled", r.stdout)
        self.assertRegex(r.stdout, r"deleted [2-9]")

    def test_many_files_are_swept_within_a_short_limit(self):
        # One rm and one time reading per pass: 300 files must not take a process start per file (~65 ms each
        # here), which ran a real sweep into its 60 s limit. A 5 s limit is ample for a batched pass.
        for i in range(300):
            self.touch(f"stacknest-test.many{i}.{uuid.uuid4()}.plist")
        r = self.run_sweep(STACKNEST_SWEEP_LIMIT="5", STACKNEST_SWEEP_QUIET="1")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("deleted 300,", r.stdout)
        self.assertIn("remaining 0", r.stdout)

    def test_empty_folder_is_a_quiet_success(self):
        self.touch("com.example.keep.plist")
        r = self.run_sweep(STACKNEST_SWEEP_INTERVAL="0.1", STACKNEST_SWEEP_QUIET="0.3", STACKNEST_SWEEP_LIMIT="5")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("deleted 0", r.stdout)
        self.assertIn("remaining 0", r.stdout)
        self.assertTrue((self.tmp / "com.example.keep.plist").exists())


if __name__ == "__main__":
    unittest.main()
