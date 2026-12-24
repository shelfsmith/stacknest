"""Scripts/release/make-update-smoke-builds.sh の引数の確かめの試験（ビルドはしない）。

`--validate-only` で引数の確かめだけを走らせる。止まるべき引数（https でない URL・利用者情報の入った URL・
リポジトリの中の出力先・空でない出力先）で非ゼロになり、正しい引数で 0 になることを見る。

  python3 -m unittest Scripts/tests/test_update_smoke_builds.py
"""

import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "release" / "make-update-smoke-builds.sh"
FEED = "https://feed.example.invalid/g69-smoke/"


class ValidationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="smoke-builds-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def run_script(self, *args):
        r = subprocess.run(["bash", str(SCRIPT), "--validate-only", *args],
                           capture_output=True, text=True)
        return r.returncode, r.stdout + r.stderr

    def test_valid_arguments(self):
        rc, out = self.run_script(str(self.tmp / "out"), FEED)
        self.assertEqual(rc, 0, out)
        self.assertIn("feed https://feed.example.invalid/g69-smoke/appcast.xml", out)

    def test_trailing_slash_is_added(self):
        rc, out = self.run_script(str(self.tmp / "out"), FEED.rstrip("/"))
        self.assertEqual(rc, 0, out)
        self.assertIn("/g69-smoke/appcast.xml", out)

    def test_existing_empty_out_dir_is_accepted(self):
        (self.tmp / "out").mkdir()
        rc, out = self.run_script(str(self.tmp / "out"), FEED)
        self.assertEqual(rc, 0, out)

    def test_non_https_url_is_refused(self):
        for url in ("http://feed.example.invalid/g69-smoke/", "ftp://feed.example.invalid/",
                    "feed.example.invalid/g69-smoke/", "https://", "HTTP://feed.example.invalid/"):
            with self.subTest(url=url):
                rc, out = self.run_script(str(self.tmp / "out"), url)
                self.assertNotEqual(rc, 0, out)
                self.assertIn("https", out)

    def test_url_with_user_info_query_or_fragment_is_refused(self):
        for url in ("https://user@feed.example.invalid/x/", "https://user:pw@feed.example.invalid/x/",
                    "https://feed.example.invalid/x/?a=1", "https://feed.example.invalid/x/#f"):
            with self.subTest(url=url):
                rc, out = self.run_script(str(self.tmp / "out"), url)
                self.assertNotEqual(rc, 0, out)

    def test_out_dir_inside_repo_is_refused(self):
        for out_dir in (REPO / "smoke-out", REPO / "Scripts" / "smoke-out", REPO):
            with self.subTest(out_dir=out_dir):
                rc, out = self.run_script(str(out_dir), FEED)
                self.assertNotEqual(rc, 0, out)
                self.assertTrue("repository" in out or "not empty" in out, out)
                self.assertFalse(out_dir.exists() and out_dir.name == "smoke-out")

    def test_out_dir_containing_repo_is_refused(self):
        rc, out = self.run_script(str(REPO.parent), FEED)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("must not contain the repository", out)

    def test_non_empty_out_dir_is_refused(self):
        out_dir = self.tmp / "out"
        out_dir.mkdir()
        (out_dir / "left-over").write_text("x")
        rc, out = self.run_script(str(out_dir), FEED)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("not empty", out)
        self.assertTrue((out_dir / "left-over").exists())

    def test_non_empty_sibling_key_dir_is_refused(self):
        keys = self.tmp / "out-keys"
        keys.mkdir()
        (keys / "old.key").write_text("x")
        rc, out = self.run_script(str(self.tmp / "out"), FEED)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("out-keys", out)

    def test_wrong_argument_count(self):
        rc, _ = self.run_script(str(self.tmp / "out"))
        self.assertEqual(rc, 2)
        rc, _ = self.run_script(str(self.tmp / "out"), FEED, "extra")
        self.assertEqual(rc, 2)

    def test_validation_creates_nothing(self):
        self.run_script(str(self.tmp / "out"), FEED)
        self.assertEqual(list(self.tmp.iterdir()), [])

    def test_signatures_are_captured_before_the_expectations(self):
        # A failing $(enclosure_signature …) passed as an argument would be swallowed: the empty signature then
        # makes expect_ng "pass". Each signature is assigned first (so set -e and || die see the failure).
        text = SCRIPT.read_text()
        calls = [l for l in text.splitlines() if l.lstrip().startswith(("expect_ok ", "expect_ng "))]
        self.assertEqual(len(calls), 6, calls)
        for line in calls:
            self.assertNotIn("$(", line)
        assigns = [l.strip() for l in text.splitlines() if "=\"$(enclosure_signature " in l]
        self.assertEqual(len(assigns), 3, assigns)
        for line in assigns:
            self.assertRegex(line, r'^[A-Z_]+="\$\(enclosure_signature "[^"]+"\)" \|\| die ')
            var = line.split("=", 1)[0]
            self.assertIn(f'[[ -n "${var}" ]] || die', text)

    def test_release_notes_are_embedded(self):
        # generate_appcast embeds <zip base name>.html, so the notes must be there before it runs.
        text = SCRIPT.read_text()
        copy = text.index('cp "$NOTES_HTML" "$ZIP_DIR/StackNest-9999.html"')
        run = text.index('"$GENERATE_APPCAST" --ed-key-file "$TEST_KEY"')
        self.assertLess(copy, run)
        self.assertIn("--embed-release-notes", text[run:].split("||", 1)[0])

    def test_changelog_section_fails_when_awk_fails(self):
        # Called on the left of "||", where set -e is off: awk's own failure must reach the caller.
        body = re.search(r"^changelog_section\(\) \{\n.*?^\}\n", SCRIPT.read_text(), re.M | re.S).group()
        out = self.tmp / "section"
        for status, want in ((0, "ok"), (2, "failed")):
            with self.subTest(status=status):
                code = (f"set -euo pipefail\nawk() {{ echo part; return {status}; }}\n{body}"
                        f'changelog_section x 1.2.3 "{out}" && echo ok || echo failed\n')
                r = subprocess.run(["/bin/bash", "-c", code], capture_output=True, text=True)
                self.assertEqual(r.stdout.strip(), want, r.stderr)

    def test_script_is_executable(self):
        self.assertTrue(SCRIPT.stat().st_mode & 0o111)


if __name__ == "__main__":
    unittest.main()
