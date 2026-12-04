""".github/workflows の形の試験（release.yml を中心に、3 つのワークフローの共通の決まりも見る）。

GitHub Actions を走らせずに、リリースの手順が決めた順と権限になっているかを確かめる。
YAML は標準ライブラリで読めないので、macOS に入っている ruby の YAML（ci.yml でも使う）で JSON にしてから読む。
YAML 1.1 では `on:` のキーが true になるので、"on" と "true" の両方を見る。

  python3 -m unittest Scripts/tests/test_release_workflow.py
"""

import json
import re
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github" / "workflows"
RELEASE = WORKFLOWS / "release.yml"
CI = WORKFLOWS / "ci.yml"
SHA_USES = re.compile(r"^\s*(?:-\s+)?uses:\s+[\w.-]+/[\w./-]+@[0-9a-f]{40}\s+#\s+v\d+(?:\.\d+)*\s*$")


def load(path):
    r = subprocess.run(["ruby", "-ryaml", "-rjson", "-e", "puts JSON.dump(YAML.load_file(ARGV[0]))", str(path)],
                       capture_output=True, text=True, check=True)
    return json.loads(r.stdout)


def triggers(doc):
    return doc.get("on", doc.get("true"))


def all_workflows():
    return sorted(WORKFLOWS.glob("*.yml"))


class ReleaseWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.doc = load(RELEASE)
        cls.text = RELEASE.read_text()
        # The workflow without its comment lines (comments may name what the workflow must not do).
        cls.code = "\n".join(l for l in cls.text.splitlines() if not l.lstrip().startswith("#"))
        cls.job = cls.doc["jobs"]["release"]
        cls.steps = cls.job["steps"]

    def index(self, pred, what):
        found = [i for i, s in enumerate(self.steps) if pred(s)]
        self.assertEqual(len(found), 1, f"expected exactly one step that {what}, found {len(found)}")
        return found[0]

    def run_index(self, needle):
        return self.index(lambda s: needle in s.get("run", ""), f"runs {needle!r}")

    def uses_index(self, action):
        return self.index(lambda s: s.get("uses", "").startswith(action + "@"), f"uses {action}")

    def test_only_tag_pushes_start_a_release(self):
        self.assertEqual(triggers(self.doc), {"push": {"tags": ["v*"]}})
        self.assertFalse("workflow_dispatch" in self.code, "workflow_dispatch is back")
        self.assertFalse("inputs.tag" in self.code, "inputs.tag is back")

    def test_workflow_permissions_are_read_only(self):
        self.assertEqual(self.doc["permissions"], {"contents": "read"})

    def test_release_job_uses_the_release_environment_and_minimal_permissions(self):
        env = self.job.get("environment")
        self.assertEqual(env if isinstance(env, str) else (env or {}).get("name"), "release")
        self.assertEqual(self.job["permissions"],
                         {"contents": "write", "id-token": "write", "attestations": "write"})

    def test_p12_import_immediately_precedes_signing(self):
        imp = self.run_index("security import")
        sign = self.run_index("Scripts/release/sign-app.sh")
        self.assertEqual(imp + 1, sign)
        # The identity enters the runner only after every build step.
        for needle in ("brew install", "fetch-libarchive-headers.sh", "xcodegen generate", "xcodebuild",
                       "swift build"):
            self.assertLess(self.run_index(needle), imp, needle)

    def test_libarchive_headers_match_the_runtime_library(self):
        # Same as ci.yml: without vendor/ the build compiles against Homebrew's headers.
        fetch = self.run_index("./Scripts/fetch-libarchive-headers.sh")
        self.assertLess(self.run_index("brew install"), fetch)
        self.assertLess(fetch, self.run_index("xcodegen generate"))
        self.assertLess(fetch, self.run_index("xcodebuild"))
        self.assertLess(fetch, self.run_index("swift build"))

    def test_no_signing_before_sign_app(self):
        sign = self.run_index("Scripts/release/sign-app.sh")
        for s in self.steps[:sign]:
            self.assertNotRegex(s.get("run", ""), r"(?m)^\s*codesign\s", s.get("name"))
        self.assertNotRegex(self.code, r"\bSIGN_ID\b", "the old SIGN_ID export is back")

    def test_check_runs_strict_after_signing_then_the_anonymity_check(self):
        sign = self.run_index("Scripts/release/sign-app.sh")
        check = self.run_index("Scripts/release/check-release-app.sh")
        anon = self.index(lambda s: "ANONYMITY_PATTERNS" in s.get("env", {}), "checks ANONYMITY_PATTERNS")
        self.assertLess(sign, check)
        self.assertLessEqual(check, anon)
        self.assertFalse("--allow-" in self.code, "a test-only --allow-* flag in release.yml")
        self.assertFalse("STACKNEST_TEST_DR_FILE" in self.code, "the test-only DR override in release.yml")
        self.assertTrue("secrets.ANONYMITY_PATTERNS" in self.code, "the anonymity check lost its secret")

    def test_zip_checksum_attestation_then_draft_release(self):
        check = self.run_index("Scripts/release/check-release-app.sh")
        zip_ = self.run_index("ditto -c -k")
        sha = self.run_index("shasum -a 256")
        attest = self.uses_index("actions/attest-build-provenance")
        create = self.run_index("gh release create")
        self.assertLess(check, zip_)
        self.assertLess(zip_, sha)
        self.assertLess(sha, attest)
        self.assertLess(attest, create)
        self.assertRegex(self.steps[sha]["run"], r'shasum -a 256 "StackNest-\$\{TAG\}\.zip" > "StackNest-\$\{TAG\}\.zip\.sha256"')

    def test_attestation_subject_is_the_zip(self):
        attest = self.steps[self.uses_index("actions/attest-build-provenance")]
        self.assertEqual(attest.get("with"), {"subject-path": "StackNest-${{ steps.tag.outputs.tag }}.zip"})

    def test_release_is_a_draft_on_an_existing_tag(self):
        run = self.steps[self.run_index("gh release create")]["run"]
        self.assertIn("--draft", run)
        self.assertIn("--verify-tag", run)
        self.assertIn('"StackNest-${TAG}.zip"', run)
        self.assertIn('"StackNest-${TAG}.zip.sha256"', run)

    def delete_steps(self):
        return [i for i, s in enumerate(self.steps) if "security delete-keychain" in s.get("run", "")]

    def test_keychain_is_removed_always(self):
        last = self.steps[-1]
        self.assertIn("security delete-keychain", last.get("run", ""))
        self.assertEqual(last.get("if"), "always()")

    def test_keychain_is_dropped_right_after_the_strict_check(self):
        imp = self.run_index("security import")
        check = self.run_index("Scripts/release/check-release-app.sh")
        first_delete = self.delete_steps()[0]
        self.assertEqual(first_delete, check + 1)
        self.assertIsNone(self.steps[first_delete].get("if"))
        # While the identity is in the keychain, no third-party action and no gh runs.
        for s in self.steps[imp:first_delete]:
            self.assertNotIn("uses", s, s.get("name"))
            self.assertNotRegex(s.get("run", ""), r"(?m)(^|[\s;&|(])gh\s", s.get("name"))

    def test_notes_tell_old_versions_to_update_by_hand(self):
        notes = self.steps[self.run_index("CHANGELOG.md > ")]["run"]
        self.assertIn("0.18.0", notes)
        self.assertIn("0.17.1", notes)


class AllWorkflowsTests(unittest.TestCase):
    def test_every_action_is_pinned_by_commit_sha(self):
        for path in all_workflows():
            lines = [l for l in path.read_text().splitlines() if re.match(r"^\s*(-\s+)?uses:", l)]
            self.assertTrue(lines, path.name)
            for line in lines:
                self.assertRegex(line, SHA_USES, f"{path.name}: {line.strip()}")

    def test_every_checkout_drops_the_credentials(self):
        for path in all_workflows():
            for name, job in load(path)["jobs"].items():
                for step in job.get("steps", []):
                    if step.get("uses", "").startswith("actions/checkout@"):
                        self.assertIs((step.get("with") or {}).get("persist-credentials"), False,
                                      f"{path.name}:{name}")

    def test_ci_runs_the_release_tests(self):
        text = CI.read_text()
        self.assertIn("python3 -m unittest Scripts/tests/test_release_scripts.py", text)
        self.assertIn("python3 -m unittest Scripts/tests/test_release_workflow.py", text)
        self.assertIn("python3 -m unittest Scripts/tests/test_third_party_notices.py", text)
        self.assertIn("python3 -m unittest Scripts/tests/test_update_smoke_builds.py", text)


if __name__ == "__main__":
    unittest.main()
