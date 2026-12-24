"""App/StackNest/Resources/ThirdPartyNotices.txt の試験。

- アプリ・helper にリンクされるパッケージ（Scripts/release/generate-third-party-notices.py が製品の依存の
  グラフからたどったもの）と Sparkle・vendoring の foliate-js / zip.js が、全部見出し（`Package: <名前>`）を持つ。
- 生成し直しても差分が無い（checkouts から決まった並びで作られ、コミットしたものが最新）。

上の 2 つは SwiftPM の checkouts（`swift package resolve` と App の `-resolvePackageDependencies`）が要るので、
無い環境（CI）では飛ばす。見出しの版が Package.resolved・project.yml の版と合うことの検査（PinnedVersionsTests）は
checkouts が要らず、CI の build-app ジョブ（ビルドの前）でも走る。

  python3 -m unittest Scripts/tests/test_third_party_notices.py
"""

import importlib.util
import re
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "release" / "generate-third-party-notices.py"
NOTICES = REPO / "App" / "StackNest" / "Resources" / "ThirdPartyNotices.txt"
HAVE_CHECKOUTS = ((REPO / ".build" / "checkouts").is_dir()
                  and (REPO / "App" / "build" / "SourcePackages" / "checkouts" / "Sparkle").is_dir())


def load_generator():
    spec = importlib.util.spec_from_file_location("generate_third_party_notices", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # dataclasses looks the module up while it loads
    spec.loader.exec_module(module)
    return module


@unittest.skipUnless(HAVE_CHECKOUTS, "SwiftPM checkouts are not resolved")
class ThirdPartyNoticesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.gen = load_generator()
        cls.linked = cls.gen.linked_packages()
        cls.text = NOTICES.read_text(encoding="utf-8") if NOTICES.exists() else ""
        cls.headings = set(re.findall(r"^Package: (.+)$", cls.text, re.MULTILINE))

    def test_core_packages_are_linked(self):
        # Sanity check on the traversal itself: the direct dependencies the app uses.
        for identity in ("grdb.swift", "hummingbird", "washi", "swift-argument-parser",
                         "stacknestviewerkit", "swift-nio"):
            self.assertIn(identity, self.linked)
        # HummingbirdTesting (tests only) pulls in async-http-client; it is not linked.
        self.assertNotIn("async-http-client", self.linked)

    def test_every_linked_package_has_a_heading(self):
        resolved = self.gen.load_resolved()
        for identity in self.linked:
            name = self.gen.checkout_dir(resolved[identity]["location"]).name
            self.assertIn(name, self.headings, f"{identity} has no heading")

    def test_sparkle_and_vendored_web_files_have_headings(self):
        for name in ("Sparkle", "foliate-js", "zip.js"):
            self.assertIn(name, self.headings)

    def test_sparkle_includes_its_external_licenses(self):
        self.assertIn("EXTERNAL LICENSES", self.text)
        self.assertIn("bsdiff", self.text)
        self.assertIn("sais-lite", self.text)

    def test_header_explains_libarchive(self):
        self.assertIn("libarchive", self.text.split("Contents", 1)[0])

    def test_regenerating_produces_no_diff(self):
        self.assertEqual(self.gen.render(self.gen.collect_entries()), self.text)


class PinnedVersionsTests(unittest.TestCase):
    """checkouts の要らない検査（CI では build-app ジョブのビルドの前に走る）。

    版を上げて ThirdPartyNotices.txt を作り直し忘れると、見出しの版が Package.resolved・project.yml と食い違う。
    """

    @classmethod
    def setUpClass(cls):
        cls.gen = load_generator()
        cls.text = NOTICES.read_text(encoding="utf-8")
        cls.pins = list(cls.gen.load_resolved().values())
        cls.sparkle = cls.gen.app_sparkle()[1]

    def test_the_bundled_notices_match_the_pinned_versions(self):
        self.assertEqual(self.gen.pinned_version_mismatches(self.text, self.pins, self.sparkle), [])

    def test_a_bumped_pin_is_reported(self):
        pins = [dict(p, state=dict(p["state"], version="99.0.0")) if p["identity"] == "grdb.swift" else p
                for p in self.pins]
        problems = self.gen.pinned_version_mismatches(self.text, pins, self.sparkle)
        self.assertEqual(len(problems), 1)
        self.assertIn("GRDB.swift", problems[0])

    def test_a_bumped_sparkle_is_reported(self):
        problems = self.gen.pinned_version_mismatches(self.text, self.pins, "9.9.9")
        self.assertEqual(len(problems), 1)
        self.assertIn("Sparkle", problems[0])

    def test_a_removed_pin_is_reported(self):
        pins = [p for p in self.pins if p["identity"] != "washi"]
        problems = self.gen.pinned_version_mismatches(self.text, pins, self.sparkle)
        self.assertEqual(len(problems), 1)
        self.assertIn("Washi", problems[0])


class AppCheckoutsOptionTests(unittest.TestCase):
    """--app-checkouts で Sparkle の checkouts の場所を差し替えられる（release.yml は build/SourcePackages）。

    ルートの checkouts の要らない形にするため、パッケージのグラフは空に差し替える。
    """

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="notices-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.gen = load_generator()
        self.gen.linked_graph = lambda: ({}, {})
        self.gen.load_resolved = lambda: {}
        sparkle = self.tmp / "checkouts" / "Sparkle"
        sparkle.mkdir(parents=True)
        (sparkle / "LICENSE").write_text("UNIQUE-SPARKLE-LICENSE-TEXT\n")

    def test_sparkle_license_is_read_from_the_given_folder(self):
        out = self.tmp / "notices.txt"
        code = self.gen.main(["--app-checkouts", str(self.tmp / "checkouts"), "--output", str(out)])
        self.assertEqual(code, 0)
        text = out.read_text(encoding="utf-8")
        self.assertIn("UNIQUE-SPARKLE-LICENSE-TEXT", text)
        self.assertIn("--- LICENSE ---", text)       # shown relative to the checkout, not as a machine path
        self.assertNotIn(str(self.tmp), text)

    def test_check_with_app_checkouts(self):
        out = self.tmp / "notices.txt"
        args = ["--app-checkouts", str(self.tmp / "checkouts"), "--output", str(out)]
        self.assertEqual(self.gen.main(args), 0)
        self.assertEqual(self.gen.main(["--check"] + args), 0)
        out.write_text("stale\n")
        self.assertEqual(self.gen.main(["--check"] + args), 1)

    def test_missing_sparkle_in_the_given_folder_fails(self):
        self.assertEqual(self.gen.main(["--check", "--app-checkouts", str(self.tmp / "nowhere"),
                                        "--output", str(self.tmp / "n.txt")]), 2)


if __name__ == "__main__":
    unittest.main()
