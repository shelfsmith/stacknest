""".github/workflows の形の試験（release.yml を中心に、3 つのワークフローの共通の決まりも見る）。

GitHub Actions を走らせずに、リリースの手順が決めた順と権限になっているかを確かめる。
YAML は標準ライブラリで読めないので、macOS に入っている ruby の YAML（ci.yml でも使う）で JSON にしてから読む。
YAML 1.1 では `on:` のキーが true になるので、"on" と "true" の両方を見る。

  python3 -m unittest Scripts/tests/test_release_workflow.py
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

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github" / "workflows"
RELEASE = WORKFLOWS / "release.yml"
CI = WORKFLOWS / "ci.yml"
PUBLISH = Path(__file__).resolve().parents[1] / "release" / "publish-release.sh"
# Tags both scripts must judge the same way (publish-release.sh's rule is the reference).
TAG_SAMPLES = ("v1.2.3", "v0.18.0", "v10.20.30", "v1.2.3-rc.1", "v1.2.3-beta", "v1.2.3-rc.1.2",
               "v1.2.3.4", "v1.2.3-", "v1.2.3-rc..1", "v1.2.3-rc.", "v1.2.3-rc_1", "v1.2", "1.2.3",
               "v1.2.3 ", "v1.2.3;x", "v1.2.3-rc.1/x", "vX.Y.Z")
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

    def test_release_build_turns_coverage_off(self):
        # The auto-generated scheme synthesizes CLANG_COVERAGE_MAPPING=YES even for a Release build (G70).
        self.assertIn("CLANG_COVERAGE_MAPPING=NO", self.steps[self.run_index("-configuration Release")]["run"])

    def test_release_build_uses_only_the_resolved_versions(self):
        # G70: a dependency drift stops the release instead of shipping other versions.
        self.assertIn("-onlyUsePackageVersionsFromResolvedFile",
                      self.steps[self.run_index("-configuration Release")]["run"])
        self.assertIn("--only-use-versions-from-resolved-file", self.steps[self.run_index("swift build")]["run"])
        pin = self.run_index("Scripts/install-app-package-resolved.sh")
        self.assertEqual(self.steps[pin].get("name"), "Pin the App's package versions")
        self.assertLess(self.run_index("xcodegen generate"), pin)
        self.assertLess(pin, self.run_index("-configuration Release"))

    def test_p12_import_immediately_precedes_signing(self):
        imp = self.run_index("security import")
        sign = self.run_index("Scripts/release/sign-app.sh")
        self.assertEqual(imp + 1, sign)
        # The identity enters the runner only after every build step.
        for needle in ("brew install", "fetch-libarchive-headers.sh", "xcodegen generate", "xcodebuild",
                       "swift build"):
            self.assertLess(self.run_index(needle), imp, needle)

    def test_p12_is_removed_even_when_import_fails(self):
        # The trap is set before the p12 is written, so a failing `security import` (set -e) still removes it.
        run = self.steps[self.run_index("security import")]["run"]
        write = run.index('> "$RUNNER_TEMP/cert.p12"')
        self.assertLess(run.index("umask 077"), write)
        self.assertLess(run.index("""trap 'rm -f "$RUNNER_TEMP/cert.p12"' EXIT"""), write)

    def test_release_checks_third_party_notices(self):
        # Sparkle is in build/SourcePackages/checkouts (-derivedDataPath build); the root checkouts exist only
        # after the helper's swift build. The check runs before the identity enters the runner.
        notices = self.run_index(
            "generate-third-party-notices.py --check --app-checkouts build/SourcePackages/checkouts")
        self.assertLess(self.run_index("swift build"), notices)
        self.assertLess(notices, self.run_index("security import"))
        self.assertEqual(self.steps[self.run_index("swift build")].get("name"), "Build & embed universal helper")
        self.assertEqual(self.steps[self.run_index("security import")].get("name"),
                         "Import signing certificate (self-signed, anonymous)")

    def monotonic_index(self):
        return self.run_index("Scripts/release/check-build-monotonic.sh")

    def test_release_checks_build_is_monotonic_before_build(self):
        mono = self.monotonic_index()
        self.assertNotEqual(mono, self.version_check_index())
        self.assertLess(mono, self.run_index("-configuration Release"))
        self.assertLess(mono, self.run_index("security import"))
        self.assertNotIn("${{", self.steps[mono]["run"])

    def test_monotonic_step_passes_project_build_and_feed(self):
        # Run the step against a fake check script: it gets project.yml's CFBundleVersion and the feed URL.
        tree = self.check_tree("0.18.3", "## [0.18.3] - d", "## [0.18.3] - d")
        rel = tree / "Scripts" / "release"
        rel.mkdir(parents=True)
        fake = rel / "check-build-monotonic.sh"
        fake.write_text('#!/bin/bash\nprintf \'%s\\n\' "$@" > "$(dirname "$0")/args"\n')
        fake.chmod(0o755)
        r = self.run_step(self.monotonic_index(), {}, tree)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((rel / "args").read_text().splitlines(),
                         ["19", "https://github.com/shelfsmith/stacknest/releases/latest/download/appcast.xml"])
        fake.write_text("#!/bin/bash\nexit 1\n")
        self.assertNotEqual(self.run_step(self.monotonic_index(), {}, tree).returncode, 0)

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

    def run_step(self, index, env, cwd):
        """Run one step's script with bash -e (as Actions does) in cwd; return the CompletedProcess."""
        script = self.steps[index]["run"]
        full_env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", **env}
        return subprocess.run(["/bin/bash", "-e", "-c", script], capture_output=True, text=True,
                              env=full_env, cwd=str(cwd))

    def resolve_index(self):
        return self.index(lambda s: s.get("id") == "tag", "resolves the tag")

    def test_tag_rule_matches_publish_release(self):
        m = re.search(r"""\[\[ "\$TAG" =~ (\S+) \]\] \|\| usage""", PUBLISH.read_text())
        self.assertIsNotNone(m, "publish-release.sh's tag rule not found")
        publish_re = m.group(1)
        tmp = Path(tempfile.mkdtemp(prefix="release-workflow-test-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        for tag in TAG_SAMPLES:
            with self.subTest(tag=tag):
                want = subprocess.run(["/bin/bash", "-c", f'[[ "$1" =~ {publish_re} ]]', "_", tag]).returncode == 0
                out = tmp / "out"
                out.write_text("")
                r = self.run_step(self.resolve_index(), {"REF_NAME": tag, "GITHUB_OUTPUT": str(out)}, tmp)
                self.assertEqual(r.returncode == 0, want, r.stdout + r.stderr)
                if want:
                    lines = out.read_text().splitlines()
                    self.assertIn(f"tag={tag}", lines)
                    self.assertIn("prerelease=" + ("true" if "-" in tag else "false"), lines)

    def version_check_index(self):
        return self.index(lambda s: "CFBundleShortVersionString" in s.get("run", ""),
                          "checks the version against the tag")

    def test_version_and_changelog_are_checked_before_building(self):
        check = self.version_check_index()
        self.assertEqual(check, self.resolve_index() + 1)
        for needle in ("brew install", "fetch-libarchive-headers.sh", "xcodegen generate", "xcodebuild",
                       "swift build", "security import"):
            self.assertLess(check, self.run_index(needle), needle)
        step = self.steps[check]
        # The tag reaches the script only through env, never as ${{ }} inside run.
        self.assertEqual(step.get("env"), {"TAG": "${{ steps.tag.outputs.tag }}"})
        self.assertNotIn("${{", step["run"])

    def check_tree(self, version, ja_heading, en_heading):
        tmp = Path(tempfile.mkdtemp(prefix="release-workflow-test-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "App").mkdir()
        (tmp / "App" / "project.yml").write_text(
            "targets:\n  StackNest:\n    info:\n      properties:\n"
            f'        CFBundleShortVersionString: "{version}"\n        CFBundleVersion: "19"\n')
        (tmp / "CHANGELOG.md").write_text(f"# Changelog\n\n{ja_heading}\n\n- x\n\n## [0.17.1] - y\n")
        (tmp / "CHANGELOG.en.md").write_text(f"# Changelog\n\n{en_heading}\n\n- x\n\n## [0.17.1] - y\n")
        return tmp

    def test_version_and_changelog_check_behaviour(self):
        cases = [
            # (tag, project.yml version, ja heading, en heading, passes)
            ("v0.18.0", "0.18.0", "## [0.18.0] - d — 日", "## [0.18.0] - d — en", True),
            ("v0.19.0-rc.1", "0.19.0-rc.1", "## [0.19.0-rc.1] - d", "## [0.19.0-rc.1] - d", True),
            ("v0.18.0", "0.17.1", "## [0.18.0] - d", "## [0.18.0] - d", False),      # version not bumped
            ("v0.18.0", "0.18.0", "## [0.17.2] - d", "## [0.18.0] - d", False),      # no Japanese section
            ("v0.18.0", "0.18.0", "## [0.18.0] - d", "## [0.17.2] - d", False),      # no English section
            ("v0.18.0", "0.18.0", "## [0.18.0-rc.1] - d", "## [0.18.0] - d", False), # prerelease heading only
            ("v0.18.0", "0.18.0", "## [0x18y0] - d", "## [0.18.0] - d", False),      # dots are not wildcards
            ("v0.19.0-rc.1", "0.19.0-rc.1", "## [0.19.0] - d", "## [0.19.0-rc.1] - d", False),
        ]
        for tag, version, ja, en, ok in cases:
            with self.subTest(tag=tag, version=version, ja=ja, en=en):
                tree = self.check_tree(version, ja, en)
                r = self.run_step(self.version_check_index(), {"TAG": tag}, tree)
                self.assertEqual(r.returncode == 0, ok, r.stdout + r.stderr)
                if not ok:
                    self.assertIn("::error::", r.stdout + r.stderr)

    def test_notes_take_the_section_by_its_exact_heading(self):
        # "## [0x18y0]" matches "^## \\[0.18.0\\]" as a regex; the notes must hold only the real section.
        tmp = Path(tempfile.mkdtemp(prefix="release-workflow-test-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "CHANGELOG.md").write_text("# Changelog\n\n## [0x18y0] - decoy\n\n- DECOY ITEM\n\n"
                                          "## [0.18.0] - d\n\n- REAL ITEM\n\n## [0.17.1] - y\n\n- OLD ITEM\n")
        r = self.run_step(self.run_index("CHANGELOG.md > "), {"TAG": "v0.18.0", "RUNNER_TEMP": str(tmp)}, tmp)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        notes = (tmp / "notes.md").read_text()
        self.assertIn("REAL ITEM", notes)
        self.assertNotIn("DECOY ITEM", notes)
        self.assertNotIn("OLD ITEM", notes)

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
        self.assertIn("python3 -m unittest Scripts/tests/test_publish_release.py", text)
        self.assertIn("python3 -m unittest Scripts/tests/test_release_notes.py", text)
        self.assertIn("python3 -m unittest Scripts/tests/test_package_resolved.py", text)

    def test_ci_checks_third_party_notices(self):
        # build-app uses the default DerivedData (no -derivedDataPath): the step asks xcodebuild where it is.
        steps = load(CI)["jobs"]["build-app"]["steps"]
        found = [s for s in steps
                 if "generate-third-party-notices.py --check --app-checkouts" in s.get("run", "")]
        self.assertEqual(len(found), 1)
        run = found[0]["run"]
        self.assertIn("SourcePackages/checkouts", run)
        self.assertIn("BUILD_DIR", run)
        # The root checkouts are not there in this job (no swift build): resolve them first.
        self.assertIn("swift package resolve --only-use-versions-from-resolved-file", run)
        # Under pipefail, a reader that stops early (awk's exit, grep -q) makes the writer die of SIGPIPE.
        self.assertNotRegex(run, r"\|\s*awk[^\n]*\bexit\b", "awk exits early while reading a pipe")
        self.assertNotRegex(run, r"\|\s*grep\s+-q", "grep -q reads a pipe")

    def test_ci_notices_step_derives_the_checkouts_from_build_dir(self):
        # Run the step with fakes: xcodebuild prints a long settings list (enough to fill a pipe), swift and
        # python3 record their arguments. The checkouts must be <DerivedData>/SourcePackages/checkouts.
        steps = load(CI)["jobs"]["build-app"]["steps"]
        (step,) = [s for s in steps if "generate-third-party-notices.py --check" in s.get("run", "")]
        tmp = Path(tempfile.mkdtemp(prefix="ci-notices-test-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        fake = tmp / "bin"
        fake.mkdir()
        dd = "/fake/DerivedData/StackNest-abc"
        filler = "".join(f"    SETTING_{i} = {'x' * 60}\\n" for i in range(3000))
        scripts = {
            "xcodebuild": f"#!/bin/bash\nprintf 'Build settings for action build:\\n'\n"
                          f"printf '    ARCHS = arm64\\n    BUILD_DIR = {dd}/Build/Products\\n'\n"
                          f"printf '{filler}'\nprintf '    BUILD_DIR = /second/Build/Products\\n'\n",
            "swift": f'#!/bin/bash\nprintf \'%s\\n\' "$@" > "{tmp}/swift.args"\n',
            "python3": f'#!/bin/bash\nprintf \'%s\\n\' "$@" > "{tmp}/python3.args"\n',
        }
        for name, body in scripts.items():
            (fake / name).write_text(body)
            (fake / name).chmod(0o755)
        r = subprocess.run(["/bin/bash", "-e", "-c", step["run"]], capture_output=True, text=True, cwd=str(tmp),
                           env={"PATH": f"{fake}:/usr/bin:/bin", "LANG": "en_US.UTF-8"})
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((tmp / "python3.args").read_text().splitlines(),
                         ["Scripts/release/generate-third-party-notices.py", "--check", "--app-checkouts",
                          f"{dd}/SourcePackages/checkouts"])
        self.assertIn("--only-use-versions-from-resolved-file", (tmp / "swift.args").read_text())

    def test_ci_uses_only_the_resolved_versions(self):
        # G70: every SwiftPM resolve/build/test and every xcodebuild action uses only the pinned versions.
        # `-showBuildSettings` (and `-version`) run no action, so they are left alone.
        doc = load(CI)
        xcodebuild_runs = swift_runs = 0
        for name, job in doc["jobs"].items():
            steps = job.get("steps", [])
            for step in steps:
                run = step.get("run", "")
                # One command per logical line (backslash continuations joined).
                for cmd in run.replace("\\\n", " ").splitlines():
                    if re.search(r"\bxcodebuild\b", cmd) and "-scheme" in cmd and "-showBuildSettings" not in cmd:
                        xcodebuild_runs += 1
                        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", cmd, f"{name}: {cmd.strip()}")
                    if re.search(r"\bswift (build|test|package resolve)\b", cmd):
                        swift_runs += 1
                        self.assertIn("--only-use-versions-from-resolved-file", cmd, f"{name}: {cmd.strip()}")
            gen = [i for i, s in enumerate(steps) if "xcodegen generate" in s.get("run", "")]
            if gen:
                pin = [i for i, s in enumerate(steps)
                       if "Scripts/install-app-package-resolved.sh" in s.get("run", "")]
                self.assertEqual(len(pin), 1, f"{name}: expected one step that pins the App's packages")
                self.assertEqual(steps[pin[0]].get("name"), "Pin the App's package versions")
                self.assertLess(gen[0], pin[0], name)
                first_xcodebuild = min(i for i, s in enumerate(steps)
                                       if re.search(r"\bxcodebuild\b", s.get("run", "")))
                self.assertLess(pin[0], first_xcodebuild, name)
        self.assertGreaterEqual(xcodebuild_runs, 2)
        self.assertGreaterEqual(swift_runs, 3)


if __name__ == "__main__":
    unittest.main()
