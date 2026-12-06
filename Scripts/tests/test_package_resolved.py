"""App/Package.resolved（App のプロジェクトが解決する pin）とルートの Package.resolved の整合を確かめる。

Xcode は App のプロジェクトの workspace に Package.resolved が無いとルートのものを読み書きする
（Sparkle の pin を足してルートを汚す）。そこで App 側の pin を App/Package.resolved に置き、
Scripts/install-app-package-resolved.sh で生成したプロジェクトの workspace へ写してから
`-onlyUsePackageVersionsFromResolvedFile` でビルドする（G70）。
"""
import json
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
ROOT_RESOLVED = ROOT / "Package.resolved"
APP_RESOLVED = ROOT / "App" / "Package.resolved"
PROJECT_YML = ROOT / "App" / "project.yml"
INSTALL = ROOT / "Scripts" / "install-app-package-resolved.sh"
TARGET = Path("App/StackNest.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")


def pins(path):
    return {p["identity"]: p for p in json.loads(path.read_text())["pins"]}


class PackageResolvedTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = pins(ROOT_RESOLVED)
        cls.app = pins(APP_RESOLVED)

    def test_shared_pins_match_the_root(self):
        for identity in sorted(self.root.keys() & self.app.keys()):
            for key in ("version", "revision"):
                self.assertEqual(self.app[identity]["state"].get(key), self.root[identity]["state"].get(key),
                                 f"{identity} {key}")

    def test_app_has_every_root_pin(self):
        self.assertEqual(sorted(self.root.keys() - self.app.keys()), [])

    def test_only_sparkle_is_app_only(self):
        self.assertEqual(sorted(self.app.keys() - self.root.keys()), ["sparkle"])

    def test_sparkle_pin_matches_project_yml(self):
        m = re.search(r"^\s*exactVersion:\s*\"?([0-9][0-9A-Za-z.\-]*)\"?\s*$", PROJECT_YML.read_text(), re.M)
        self.assertIsNotNone(m, "no exactVersion in App/project.yml")
        self.assertEqual(self.app["sparkle"]["state"]["version"], m.group(1))

    def test_install_script_requires_the_project(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp)
            (fake / "App").mkdir()
            shutil.copy(APP_RESOLVED, fake / "App" / "Package.resolved")
            (fake / "Scripts").mkdir()
            script = fake / "Scripts" / INSTALL.name
            shutil.copy(INSTALL, script)
            os.chmod(script, 0o755)

            r = subprocess.run([str(script)], cwd=fake, capture_output=True, text=True)
            self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
            self.assertIn("run xcodegen first", r.stderr)
            self.assertFalse((fake / TARGET).exists())

            (fake / "App" / "StackNest.xcodeproj").mkdir()
            r = subprocess.run([str(script)], cwd=fake, capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual((fake / TARGET).read_bytes(), APP_RESOLVED.read_bytes())

    def test_install_script_is_executable(self):
        self.assertTrue(os.access(INSTALL, os.X_OK))


if __name__ == "__main__":
    unittest.main()
