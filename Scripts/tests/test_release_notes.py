"""Scripts/release/release-notes.py（更新の画面に出す説明の HTML）の試験。

  python3 -m unittest Scripts/tests/test_release_notes.py
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "release" / "release-notes.py"
STYLE = "<style>.sparkle-installed-version, .sparkle-installed-version ~ section { display: none }</style>"


class ReleaseNotesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="release-notes-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def section(self, name, text):
        path = self.tmp / name
        path.write_text(text, encoding="utf-8")
        return str(path)

    def triple(self, build):
        return [build, self.section(f"ja-{build}", f"### 見出し{build}\n\n- 項目{build}\n"),
                self.section(f"en-{build}", f"### Heading{build}\n\n- Item{build}\n")]

    def run_script(self, *args):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, text=True,
                              encoding="utf-8")

    def render(self, ja, en="### E\n"):
        r = self.run_script("v0.18.4", "23", self.section("ja", ja), self.section("en", en))
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def test_script_is_executable(self):
        self.assertTrue(os.access(SCRIPT, os.X_OK))

    def test_layout(self):
        r = self.run_script("v0.18.4", *self.triple("23"), *self.triple("22"), *self.triple("21"))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stderr, "")
        self.assertTrue(r.stdout.startswith(STYLE), r.stdout[:200])
        self.assertEqual(r.stdout.count("<hr>"), 1)
        ja, en = r.stdout[len(STYLE):].split("<hr>")
        for half, heading, link in ((ja, "見出し", "全文は"), (en, "Heading", "for the full history")):
            half = half.strip()
            self.assertTrue(half.startswith("<div>") and half.endswith("</div>"), half)
            self.assertEqual(half.count("<div>"), 1)
            sections = re.findall(r'<section data-sparkle-version="([^"]*)">(.*?)</section>', half, re.S)
            self.assertEqual([b for b, _ in sections], ["23", "22", "21"])
            for build, body in sections:
                self.assertIn(f"<h3>{heading}{build}</h3>", body)
            # The link stays visible whatever is installed: it is after the sections, not inside one.
            self.assertGreater(half.index(link), half.rindex("</section>"))
            self.assertIn("releases/tag/v0.18.4", half)
        self.assertIn("blob/main/CHANGELOG.md", ja)
        self.assertIn("blob/main/CHANGELOG.en.md", en)

    def test_sections_do_not_leak_into_each_other(self):
        # A section that ends inside a nested list must be closed before the next one starts.
        ja = self.section("ja", "### A\n\n- 外\n  - 内")
        r = self.run_script("v0.18.4", "23", ja, ja, "22", ja, ja)
        self.assertEqual(r.returncode, 0, r.stderr)
        for body in re.findall(r"<section[^>]*>(.*?)</section>", r.stdout, re.S):
            self.assertEqual((body.count("<ul>"), body.count("</ul>")), (2, 2))
            self.assertEqual((body.count("<li>"), body.count("</li>")), (2, 2))

    def test_html_rules(self):
        out = self.render("### 版\n\n> 引用\n\n- **太字**と `a<b`\n  続き & <b>タグ</b>\n  - 入れ子 [GitHub](https://github.com/x)\n"
                          "- [これ](javascript:alert(1)) <script>x</script> [平文](http://example.com)\n\n段落\n")
        self.assertIn("<blockquote><p>引用</p></blockquote>", out)
        self.assertIn("<strong>太字</strong>と <code>a&lt;b</code>", out)
        self.assertIn("<br>続き &amp; &lt;b&gt;タグ&lt;/b&gt;", out)
        self.assertIn('<ul><li>入れ子 <a href="https://github.com/x">GitHub</a>', out)
        self.assertIn("<p>段落</p>", out)
        for href in re.findall(r'href="([^"]*)"', out):
            self.assertTrue(href.startswith("https://"), href)
        for bad in ("<script", "<body", "<!doctype"):
            self.assertNotIn(bad, out.lower())

    def test_text_cannot_forge_a_mark(self):
        out = self.render('### 版\n\n- </section><section data-sparkle-version="9"><hr>\n')
        self.assertEqual(re.findall(r'<section data-sparkle-version="([^"]*)"', out), ["23", "23"])
        self.assertEqual(out.count("<hr>"), 1)

    def test_bad_arguments(self):
        good = self.triple("23")
        empty = self.section("empty", "\n  \n")
        cases = {
            "nothing": [], "tag only": ["v0.18.4"], "not triples": ["v0.18.4", *good, "22"],
            "two of three": ["v0.18.4", *good, *good[:2]],
            "build is a version": ["v0.18.4", "0.18.4", *good[1:]],
            "build is empty": ["v0.18.4", "", *good[1:]],
            "build has a newline": ["v0.18.4", "23\n", *good[1:]],
            "build has other digits": ["v0.18.4", "２３", *good[1:]],
            "empty Japanese section": ["v0.18.4", "23", empty, good[2]],
            "empty English section": ["v0.18.4", *good, "22", good[1], empty],
            "missing file": ["v0.18.4", *good, "22", good[1], str(self.tmp / "none")],
        }
        for label, args in cases.items():
            with self.subTest(label=label):
                r = self.run_script(*args)
                self.assertNotEqual(r.returncode, 0)
                self.assertEqual(r.stdout, "")
                self.assertIn("release-notes:", r.stderr)     # its own message, not a traceback


class ChangelogTests(unittest.TestCase):
    def test_both_changelogs_have_the_same_versions(self):
        # publish-release.sh reads both at the tag's commit and stops when a section is missing; see it before tagging.
        ja, en = (re.findall(r"^## \[([0-9]+\.[0-9]+\.[0-9]+)\]", (ROOT / name).read_text(encoding="utf-8"), re.M)
                  for name in ("CHANGELOG.md", "CHANGELOG.en.md"))
        self.assertTrue(ja)
        self.assertEqual(ja, en)


if __name__ == "__main__":
    unittest.main()
