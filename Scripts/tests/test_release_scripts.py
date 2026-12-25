"""Scripts/release/sign-app.sh と check-release-app.sh の試験（一時ディレクトリに作る偽の app で動かす）。

本物の「StackNest Self-Signed」は使わない: sign-app.sh には ad-hoc の identity（"-"）を渡し、
check-release-app.sh には試験専用の --allow-adhoc を付ける（付けなければ ad-hoc は落ちることも確かめる）。

偽の app は Universal の最小の実行ファイルと、本物の Sparkle.framework と同じ並びの偽の framework
（Versions/B/{Sparkle, Autoupdate, Updater.app, XPCServices, Resources} と最上位の symlink）を持つ。

  python3 -m unittest Scripts/tests/test_release_scripts.py
"""

import hashlib
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

RELEASE = Path(__file__).resolve().parents[1] / "release"
SIGN = RELEASE / "sign-app.sh"
CHECK = RELEASE / "check-release-app.sh"
MONOTONIC = RELEASE / "check-build-monotonic.sh"
KEY_FILE = RELEASE / "sparkle-public-key.txt"
DR_FILE = RELEASE / "designated-requirement.txt"
ENT_FILE = RELEASE / "StackNest.entitlements"
DLV = "com.apple.security.cs.disable-library-validation"
RELEASE_DR = ('identifier "app.shelfsmith.stacknest" and certificate leaf = '
              'H"ebe2da22499939945ab4a6e49a64019cfad905e5"')

FEED = "https://github.com/shelfsmith/stacknest/releases/latest/download/appcast.xml"
ARCHS = ["-arch", "x86_64", "-arch", "arm64"]
COVERAGE_FLAGS = ("-fprofile-instr-generate", "-fcoverage-mapping")


def apple_signed_dylib():
    """Xcode のツールチェーンにある Apple 署名の単体の dylib（macOS 用の libswiftCompatibilitySpan）。"""
    dev = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True).stdout.strip()
    found = sorted(Path(dev).glob(
        "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift-*/macosx/libswiftCompatibilitySpan.dylib"))
    return found[-1] if found else None


def release_key():
    return KEY_FILE.read_text().strip() if KEY_FILE.exists() else "missing-key-file"


def sparkle_keys(feed=FEED, key=None):
    return {
        "SUFeedURL": feed,
        "SUPublicEDKey": key if key is not None else release_key(),
        "SUVerifyUpdateBeforeExtraction": True,
        "SURequireSignedFeed": True,
        "SUSignedFeedFailureExpirationInterval": 0,
        "SUEnableAutomaticChecks": True,
        "SUAllowsAutomaticUpdates": False,
        "SUAllowsPackageUpdates": False,
        "SUEnableSystemProfiling": False,
        "SUEnableJavaScript": False,
    }


def entitlements_of(path):
    """codesign が読む entitlements を dict で返す（無ければ {}）。"""
    r = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(path)], capture_output=True)
    body = r.stdout.strip()
    return plistlib.loads(body) if body else {}


def write_plist(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        plistlib.dump(data, f)


_CACHE = {}


def compile_exe(src, out, archs=ARCHS, dylib=False, install_name=None, link=None, extra_flags=()):
    """最小の実行ファイル（dylib）を作る。同じ組み合わせは 1 回だけ clang を呼び、以後は写しを置く。"""
    out.parent.mkdir(parents=True, exist_ok=True)
    key = (tuple(archs), dylib, install_name, str(src), str(link), tuple(extra_flags))
    if key not in _CACHE:
        cached = Path(tempfile.mkdtemp(prefix="release-test-bin-")) / "bin"
        cmd = ["clang", *archs, *extra_flags, "-mmacosx-version-min=13.0", "-o", str(cached), str(src)]
        if dylib:
            cmd[1:1] = ["-dynamiclib", "-install_name", install_name]
        if link:
            cmd += [str(link), "-Wl,-rpath,@executable_path/../Frameworks"]
        subprocess.run(cmd, check=True, capture_output=True)
        _CACHE[key] = cached
    shutil.copyfile(_CACHE[key], out)
    os.chmod(out, 0o755)


def make_fake_app(root, info_extra=None, helper_archs=ARCHS, sparkle_archs=None):
    """偽の StackNest.app を root の下に作り、そのパスを返す。

    sparkle_archs: Sparkle の部品（"Sparkle"・"Autoupdate"・"Updater"）ごとの arch の指定（既定は Universal）。
    """
    sparkle_archs = sparkle_archs or {}
    src = root / "main.c"
    src.write_text("int main(void) { return 0; }\n")
    lib_src = root / "lib.c"
    lib_src.write_text("int sparkle_fake(void) { return 0; }\n")
    main_src = root / "app_main.c"
    main_src.write_text("int sparkle_fake(void);\nint main(void) { return sparkle_fake(); }\n")
    app = root / "StackNest.app"
    contents = app / "Contents"
    info = {
        "CFBundleExecutable": "StackNest",
        "CFBundleIdentifier": "test.stacknest.fake",
        "CFBundleName": "StackNest",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.0.1",
        "CFBundleVersion": "1",
        **sparkle_keys(),
    }
    info.update(info_extra or {})
    write_plist(contents / "Info.plist", info)
    fw = contents / "Frameworks" / "Sparkle.framework"
    b = fw / "Versions" / "B"
    compile_exe(lib_src, b / "Sparkle", archs=sparkle_archs.get("Sparkle", ARCHS), dylib=True,
                install_name="@rpath/Sparkle.framework/Versions/B/Sparkle")
    compile_exe(main_src, contents / "MacOS" / "StackNest", archs=sparkle_archs.get("Sparkle", ARCHS),
                link=b / "Sparkle")
    compile_exe(src, contents / "Helpers" / "stacknest-cli", archs=helper_archs)
    # Xcode copies a loose Swift back-deployment dylib next to the framework (libswiftCompatibilitySpan).
    compile_exe(lib_src, contents / "Frameworks" / "libswiftCompatibilityFake.dylib", dylib=True,
                install_name="@rpath/libswiftCompatibilityFake.dylib")

    write_plist(b / "Resources" / "Info.plist", {
        "CFBundleExecutable": "Sparkle", "CFBundleIdentifier": "test.sparkle.fake",
        "CFBundlePackageType": "FMWK", "CFBundleShortVersionString": "2.11.1", "CFBundleVersion": "1",
    })
    compile_exe(src, b / "Autoupdate", archs=sparkle_archs.get("Autoupdate", ARCHS))
    for bundle, ident, ext in (("Updater.app", "test.sparkle.updater", "APPL"),
                               ("XPCServices/Downloader.xpc", "test.sparkle.downloader", "XPC!"),
                               ("XPCServices/Installer.xpc", "test.sparkle.installer", "XPC!")):
        name = Path(bundle).stem
        write_plist(b / bundle / "Contents" / "Info.plist", {
            "CFBundleExecutable": name, "CFBundleIdentifier": ident, "CFBundlePackageType": ext,
            "CFBundleShortVersionString": "2.11.1", "CFBundleVersion": "1",
        })
        compile_exe(src, b / bundle / "Contents" / "MacOS" / name, archs=sparkle_archs.get(name, ARCHS))
    (fw / "Versions" / "Current").symlink_to("B")
    for top in ("Sparkle", "Resources", "Autoupdate", "Updater.app", "XPCServices"):
        (fw / top).symlink_to(f"Versions/Current/{top}")
    return app


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="release-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def run_script(self, script, *args, env=None):
        r = subprocess.run(["bash", str(script), *map(str, args)], capture_output=True,
                           encoding="utf-8", errors="replace", env=env)
        return r.returncode, r.stdout + r.stderr

    def sign(self, app):
        code, out = self.run_script(SIGN, app, "-")
        self.assertEqual(code, 0, out)
        return out

    def check(self, app, *flags):
        return self.run_script(CHECK, app, "--allow-adhoc", *flags)

    def edit_info(self, app, **changes):
        path = app / "Contents" / "Info.plist"
        with open(path, "rb") as f:
            info = plistlib.load(f)
        for k, v in changes.items():
            if v is None:
                info.pop(k, None)
            else:
                info[k] = v
        write_plist(path, info)


class SignAndCheck(Base):
    def test_scripts_are_executable(self):
        for script in (SIGN, CHECK, MONOTONIC):
            self.assertTrue(os.access(script, os.X_OK), script)

    def test_dr_file_holds_the_release_requirement(self):
        self.assertEqual(DR_FILE.read_text().strip(), RELEASE_DR)

    def test_entitlements_file_holds_only_disable_library_validation(self):
        with open(ENT_FILE, "rb") as f:
            self.assertEqual(plistlib.load(f), {DLV: True})

    def test_key_file_holds_the_release_public_key(self):
        self.assertEqual(release_key(), "BMbGcbw3DbZUMMc7BntclHoXeEsf9JU3avUeIeTwbAQ=")

    def test_signed_app_passes(self):
        app = make_fake_app(self.tmp)
        self.sign(app)
        code, out = self.check(app)
        self.assertEqual(code, 0, out)

    def test_sign_removes_xpc_services_and_their_top_link(self):
        app = make_fake_app(self.tmp)
        self.sign(app)
        fw = app / "Contents" / "Frameworks" / "Sparkle.framework"
        self.assertFalse((fw / "Versions" / "B" / "XPCServices").exists())
        self.assertFalse(os.path.lexists(fw / "XPCServices"))
        self.assertTrue((fw / "Versions" / "B" / "Autoupdate").exists())
        self.assertTrue((fw / "Versions" / "B" / "Updater.app").exists())

    def test_signed_app_launches_with_its_framework(self):
        # The app's disable-library-validation entitlement must let dyld load the self-signed Sparkle
        # under the hardened runtime. Some development hosts do not enforce
        # library validation, so here the test proves nothing; it is kept as a guard for CI and real
        # Macs (on the M4, 2026-12-04, Sparkle without the entitlement was refused: different Team IDs).
        app = make_fake_app(self.tmp)
        self.sign(app)
        r = subprocess.run([str(app / "Contents" / "MacOS" / "StackNest")], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_only_the_app_gets_the_entitlement(self):
        app = make_fake_app(self.tmp)
        if apple_signed_dylib():
            self.add_apple_dylib(app)
        self.sign(app)
        self.assertEqual(entitlements_of(app), {DLV: True})
        fw = app / "Contents" / "Frameworks" / "Sparkle.framework"
        for part in (app / "Contents" / "Helpers" / "stacknest-cli", fw, fw / "Versions" / "B" / "Autoupdate",
                     fw / "Versions" / "B" / "Updater.app",
                     app / "Contents" / "Frameworks" / "libswiftCompatibilityFake.dylib"):
            self.assertEqual(entitlements_of(part), {}, part)

    def test_sign_is_repeatable(self):
        app = make_fake_app(self.tmp)
        self.sign(app)
        self.sign(app)
        code, out = self.check(app)
        self.assertEqual(code, 0, out)

    def test_parts_are_signed_with_hardened_runtime(self):
        app = make_fake_app(self.tmp)
        self.sign(app)
        fw = app / "Contents" / "Frameworks" / "Sparkle.framework"
        for part in (app, app / "Contents" / "Helpers" / "stacknest-cli", fw,
                     app / "Contents" / "Frameworks" / "libswiftCompatibilityFake.dylib",
                     fw / "Versions" / "B" / "Autoupdate", fw / "Versions" / "B" / "Updater.app"):
            r = subprocess.run(["codesign", "-dvvv", str(part)], capture_output=True, text=True)
            self.assertIn("runtime", r.stderr, f"{part}: {r.stderr}")

    def test_sign_drops_get_task_allow_from_a_debug_signature(self):
        app = make_fake_app(self.tmp)
        self.sign(app)
        ent = self.tmp / "debug.entitlements"
        write_plist(ent, {"com.apple.security.get-task-allow": True})
        subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", str(ent), str(app)],
                       check=True, capture_output=True)
        self.sign(app)
        r = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(app)],
                           capture_output=True, text=True)
        self.assertNotIn("get-task-allow", r.stdout + r.stderr)
        code, out = self.check(app)
        self.assertEqual(code, 0, out)

    def test_sign_fails_for_a_missing_app(self):
        code, _ = self.run_script(SIGN, self.tmp / "Nope.app", "-")
        self.assertNotEqual(code, 0)

    def add_apple_dylib(self, app):
        src = apple_signed_dylib()
        if src is None:
            self.skipTest("no Apple-signed libswiftCompatibilitySpan.dylib in the Xcode toolchain")
        dst = app / "Contents" / "Frameworks" / "libswiftCompatibilitySpan.dylib"
        shutil.copy2(src, dst)
        return dst

    def test_apple_signed_dylib_keeps_apple_signature(self):
        app = make_fake_app(self.tmp)
        lib = self.add_apple_dylib(app)
        out = self.sign(app)
        self.assertIn("kept with Apple's signature", out)
        r = subprocess.run(["codesign", "--verify", "-R=anchor apple", str(lib)], capture_output=True)
        self.assertEqual(r.returncode, 0, "Apple dylib was re-signed")
        code, out = self.check(app)
        self.assertEqual(code, 0, out)
        # Without the test flag the run fails (ad-hoc parts), but never because of the Apple dylib.
        code, out = self.run_script(CHECK, app)
        self.assertNotIn("libswiftCompatibilitySpan", out)

    def test_non_apple_dylib_is_still_resigned(self):
        app = make_fake_app(self.tmp)
        lib = app / "Contents" / "Frameworks" / "libswiftCompatibilityFake.dylib"
        self.sign(app)
        r = subprocess.run(["codesign", "-dvvv", str(lib)], capture_output=True, text=True)
        self.assertIn("runtime", r.stderr)
        self.assertNotIn("Authority=Software Signing", r.stderr)

    def test_sign_refuses_symlinked_sparkle_versions(self):
        app = make_fake_app(self.tmp)
        versions = app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions"
        outside = self.tmp / "outsideB"
        shutil.move(str(versions / "B"), str(outside))
        (versions / "B").symlink_to(outside)
        code, out = self.run_script(SIGN, app, "-")
        self.assertNotEqual(code, 0, out)
        self.assertTrue((outside / "XPCServices").is_dir(), "removal followed the symlink")

    def test_sign_refuses_symlinked_versions_directory(self):
        # Versions itself is a link; B and Sparkle.framework are real directories, so checking only those passes.
        app = make_fake_app(self.tmp)
        fw = app / "Contents" / "Frameworks" / "Sparkle.framework"
        outside = self.tmp / "outsideVersions"
        shutil.move(str(fw / "Versions"), str(outside))
        (fw / "Versions").symlink_to(outside)
        code, out = self.run_script(SIGN, app, "-")
        self.assertNotEqual(code, 0, out)
        self.assertTrue((outside / "B" / "XPCServices").is_dir(), "removal followed the symlink")

    def test_sign_refuses_symlinked_frameworks_directory(self):
        app = make_fake_app(self.tmp)
        frameworks = app / "Contents" / "Frameworks"
        outside = self.tmp / "outsideFrameworks"
        shutil.move(str(frameworks), str(outside))
        frameworks.symlink_to(outside)
        code, out = self.run_script(SIGN, app, "-")
        self.assertNotEqual(code, 0, out)
        self.assertTrue((outside / "Sparkle.framework" / "Versions" / "B" / "XPCServices").is_dir(),
                        "removal followed the symlink")

    def test_sign_refuses_symlinked_contents(self):
        app = make_fake_app(self.tmp)
        outside = self.tmp / "outsideContents"
        shutil.move(str(app / "Contents"), str(outside))
        (app / "Contents").symlink_to(outside)
        code, out = self.run_script(SIGN, app, "-")
        self.assertNotEqual(code, 0, out)
        self.assertTrue((outside / "Frameworks" / "Sparkle.framework" / "Versions" / "B" / "XPCServices").is_dir(),
                        "removal followed the symlink")

    def test_sign_refuses_an_app_path_that_resolves_elsewhere(self):
        # "<dir>/link/.." names <dir> to cd (logical), but the kernel resolves link first, so Contents is
        # looked up in the link target's parent. No component checked with -L is a symlink: only the
        # physical-path comparison before the removal can refuse it.
        real_parent = self.tmp / "real"
        real_parent.mkdir()
        app = make_fake_app(real_parent)
        named = self.tmp / "named"
        named.mkdir()
        (named / "link").symlink_to(app)                 # named/link/.. -> real/ physically, named/ logically
        (named / "StackNest.app").mkdir()                # what a logical cd finds
        weird = f"{named}/link/../StackNest.app"
        code, out = self.run_script(SIGN, weird, "-")
        self.assertNotEqual(code, 0, out)
        self.assertIn("resolves to", out)
        xpc = app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B" / "XPCServices"
        self.assertTrue(xpc.is_dir(), "removed although the path resolves elsewhere")

    def test_sign_ignores_cdpath(self):
        app = make_fake_app(self.tmp)
        # A relative app path is looked up in CDPATH first; a same-named directory there must not be used.
        decoy = self.tmp / "cdpath"
        (decoy / "StackNest.app" / "Contents").mkdir(parents=True)
        env = dict(os.environ, CDPATH=str(decoy))
        r = subprocess.run(["bash", str(SIGN), "StackNest.app", "-"], capture_output=True, text=True,
                           env=env, cwd=str(app.parent))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse((app / "Contents" / "Frameworks" / "Sparkle.framework" / "XPCServices").exists())

    def test_sign_refuses_symlinked_sparkle_framework(self):
        app = make_fake_app(self.tmp)
        fw = app / "Contents" / "Frameworks" / "Sparkle.framework"
        outside = self.tmp / "outside.framework"
        shutil.move(str(fw), str(outside))
        fw.symlink_to(outside)
        code, out = self.run_script(SIGN, app, "-")
        self.assertNotEqual(code, 0, out)
        self.assertTrue((outside / "Versions" / "B" / "XPCServices").is_dir(), "removal followed the symlink")

    def test_sign_fails_without_the_helper(self):
        app = make_fake_app(self.tmp)
        os.remove(app / "Contents" / "Helpers" / "stacknest-cli")
        code, out = self.run_script(SIGN, app, "-")
        self.assertNotEqual(code, 0, out)
        self.assertIn("stacknest-cli", out)

    def test_sign_fails_without_sparkle_parts(self):
        app = make_fake_app(self.tmp)
        os.remove(app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B" / "Autoupdate")
        os.remove(app / "Contents" / "Frameworks" / "Sparkle.framework" / "Autoupdate")
        code, out = self.run_script(SIGN, app, "-")
        self.assertNotEqual(code, 0, out)
        self.assertIn("Autoupdate", out)


class CheckRejects(Base):
    def setUp(self):
        super().setUp()
        self.app = make_fake_app(self.tmp)
        self.sign(self.app)

    def assert_rejected(self, needle, *flags):
        code, out = self.check(self.app, *flags)
        self.assertEqual(code, 1, out)
        self.assertIn(needle, out)

    def test_adhoc_fails_without_the_test_flag(self):
        code, out = self.run_script(CHECK, self.app)
        self.assertEqual(code, 1, out)
        self.assertIn("StackNest Self-Signed", out)

    def actual_dr(self):
        r = subprocess.run(["codesign", "-d", "-r-", str(self.app)], capture_output=True, text=True)
        # An ad-hoc signature has only an implicit requirement, printed as "# designated => cdhash …".
        line = next(l for l in (r.stdout + r.stderr).splitlines() if "designated => " in l)
        return line.split("designated => ", 1)[1]

    def check_with_dr_file(self, content):
        # Without --allow-adhoc (the DR check is skipped under it); the expected requirement comes
        # from a test-only override of the file path, so the comparison runs on the ad-hoc app.
        dr = self.tmp / "dr.txt"
        dr.write_text(content + "\n")
        env = dict(os.environ, STACKNEST_TEST_DR_FILE=str(dr))
        return self.run_script(CHECK, self.app, env=env)

    def test_designated_requirement_differs(self):
        code, out = self.check_with_dr_file(RELEASE_DR)
        self.assertEqual(code, 1, out)
        self.assertIn("designated requirement", out)

    def test_designated_requirement_matches(self):
        code, out = self.check_with_dr_file(self.actual_dr())
        self.assertEqual(code, 1, out)  # still ad-hoc, so the Authority check fails
        self.assertNotIn("designated requirement", out)

    def test_test_dr_override_is_announced(self):
        dr = self.tmp / "dr.txt"
        code, out = self.check_with_dr_file(self.actual_dr())
        self.assertIn("TEST MODE: STACKNEST_TEST_DR_FILE", out)
        self.assertIn(str(dr), out)
        code, out = self.run_script(CHECK, self.app)
        self.assertNotIn("STACKNEST_TEST_DR_FILE", out)

    def test_declared_requirement_must_be_satisfied(self):
        # An ad-hoc signature can declare any designated requirement with -r, so the printed requirement
        # matches the release one word for word; the signature itself does not satisfy it.
        subprocess.run(["codesign", "--force", "--options", "runtime", "--sign", "-",
                        "--entitlements", str(ENT_FILE), f"-r=designated => {RELEASE_DR}", str(self.app)],
                       check=True, capture_output=True)
        self.assertEqual(self.actual_dr(), RELEASE_DR)
        code, out = self.run_script(CHECK, self.app)
        self.assertEqual(code, 1, out)
        self.assertIn("does not satisfy its designated requirement", out)
        self.assertNotIn("designated requirement is '", out)       # the text compare alone would pass

    def test_every_part_must_carry_the_release_certificate_leaf(self):
        # Without the test flag, each part (not only the app) must satisfy the certificate leaf of
        # designated-requirement.txt; an ad-hoc part does not.
        code, out = self.run_script(CHECK, self.app)
        self.assertEqual(code, 1, out)
        fw = self.app / "Contents" / "Frameworks" / "Sparkle.framework"
        for part in (self.app / "Contents" / "Helpers" / "stacknest-cli", fw, fw / "Versions" / "B" / "Autoupdate",
                     fw / "Versions" / "B" / "Updater.app",
                     self.app / "Contents" / "Frameworks" / "libswiftCompatibilityFake.dylib"):
            self.assertIn(f"{part} does not satisfy certificate leaf = H\"", out)
        self.assertIn('certificate leaf = H"ebe2da22499939945ab4a6e49a64019cfad905e5"', out)

    def test_certificate_leaf_check_is_skipped_with_the_test_flag(self):
        code, out = self.check(self.app)
        self.assertEqual(code, 0, out)
        self.assertNotIn("certificate leaf", out)

    def test_release_dr_check_is_skipped_only_with_the_test_flag(self):
        code, out = self.run_script(CHECK, self.app)
        self.assertIn("designated requirement", out)
        code, out = self.check(self.app)
        self.assertEqual(code, 0, out)

    def resign_with(self, target, ents):
        ent = self.tmp / "x.entitlements"
        write_plist(ent, ents)
        subprocess.run(["codesign", "--force", "--options", "runtime", "--sign", "-",
                        "--entitlements", str(ent), str(target)], check=True, capture_output=True)

    def test_extra_entitlement_on_the_app(self):
        self.resign_with(self.app, {DLV: True, "com.apple.security.cs.allow-jit": True})
        self.assert_rejected("entitlements of the app")

    def test_app_without_the_entitlement(self):
        subprocess.run(["codesign", "--force", "--options", "runtime", "--sign", "-", str(self.app)],
                       check=True, capture_output=True)
        self.assert_rejected("entitlements of the app")

    def test_app_entitlement_set_to_false(self):
        self.resign_with(self.app, {DLV: False})
        self.assert_rejected("entitlements of the app")

    def test_entitlement_on_a_nested_part(self):
        autoupdate = self.app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B" / "Autoupdate"
        self.resign_with(autoupdate, {DLV: True})
        code, out = self.check(self.app)
        self.assertEqual(code, 1, out)
        self.assertIn("unexpected entitlements", out)
        self.assertIn("Autoupdate", out)

    def test_entitlement_on_the_helper(self):
        self.resign_with(self.app / "Contents" / "Helpers" / "stacknest-cli", {DLV: True})
        self.assert_rejected("unexpected entitlements")

    def test_get_task_allow(self):
        ent = self.tmp / "debug.entitlements"
        write_plist(ent, {"com.apple.security.get-task-allow": True, DLV: True})
        subprocess.run(["codesign", "--force", "--options", "runtime", "--sign", "-",
                        "--entitlements", str(ent), str(self.app)], check=True, capture_output=True)
        self.assert_rejected("get-task-allow")

    def test_xpc_services_put_back(self):
        b = self.app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B"
        write_plist(b / "XPCServices" / "Downloader.xpc" / "Contents" / "Info.plist", {"CFBundleExecutable": "x"})
        self.assert_rejected("XPCServices")

    def test_helper_without_hardened_runtime(self):
        helper = self.app / "Contents" / "Helpers" / "stacknest-cli"
        subprocess.run(["codesign", "--force", "--sign", "-", str(helper)], check=True, capture_output=True)
        self.assert_rejected("runtime")

    def put_helper(self, build):
        """helper を build(path) で作り直して署名し直す（計装の試験用）。"""
        helper = self.app / "Contents" / "Helpers" / "stacknest-cli"
        build(helper)
        self.sign(self.app)

    def profc_src(self):
        """記号表に出る __profc_ の記号を持つ C（C の __profc_main はリンカー私用で nm に出ないため）。"""
        src = self.tmp / "profc.c"
        src.write_text("__attribute__((used)) static int __profc_fake = 1;\nint main(void) { return 0; }\n")
        return src

    def prf_sections(self, path):
        r = subprocess.run(["otool", "-arch", "all", "-l", str(path)], check=True, capture_output=True, text=True)
        return r.stdout.count("sectname __llvm_prf")

    def profc_symbols(self, path):
        r = subprocess.run(["nm", "-arch", "all", "-a", str(path)], check=True, capture_output=True, text=True)
        return r.stdout.count("__profc_")

    def test_coverage_instrumented_helper(self):
        self.put_helper(lambda out: compile_exe(self.tmp / "main.c", out, extra_flags=COVERAGE_FLAGS))
        self.assert_rejected("coverage instrumentation")

    def test_coverage_section_without_symbols(self):
        def build(out):
            compile_exe(self.profc_src(), out, extra_flags=COVERAGE_FLAGS)
            self.assertGreater(self.profc_symbols(out), 0)
            subprocess.run(["strip", "-x", str(out)], check=True, capture_output=True)
            self.assertEqual(self.profc_symbols(out), 0)
            self.assertGreater(self.prf_sections(out), 0)
        self.put_helper(build)
        self.assert_rejected("coverage instrumentation")

    def test_coverage_symbols_without_section(self):
        # Guards the nm branch alone: no __llvm_prf section, only a __profc_ symbol.
        def build(out):
            compile_exe(self.profc_src(), out)
            self.assertEqual(self.prf_sections(out), 0)
            self.assertGreater(self.profc_symbols(out), 0)
        self.put_helper(build)
        self.assert_rejected("coverage instrumentation")

    def assert_rejected_with_coverage_on(self, covered_arch, plain_arch):
        # Both directions, so dropping `-arch all` is caught on either host arch (CI runs on arm64).
        def build(out):
            plain = self.tmp / f"plain-{plain_arch}"
            covered = self.tmp / f"covered-{covered_arch}"
            compile_exe(self.tmp / "main.c", plain, archs=["-arch", plain_arch])
            compile_exe(self.tmp / "main.c", covered, archs=["-arch", covered_arch], extra_flags=COVERAGE_FLAGS)
            subprocess.run(["lipo", "-create", str(plain), str(covered), "-output", str(out)],
                           check=True, capture_output=True)
        self.put_helper(build)
        self.assert_rejected("coverage instrumentation")

    def test_coverage_on_arm64_only(self):
        self.assert_rejected_with_coverage_on("arm64", "x86_64")

    def test_coverage_on_x86_64_only(self):
        self.assert_rejected_with_coverage_on("x86_64", "arm64")

    def assert_runtime_missing_on(self, bare_arch, runtime_arch):
        # Placed after sign-app.sh (which would re-sign everything). `lipo -create` copies each slice with
        # its own signature, so only one slice lacks the runtime flag; the check must look at every arch.
        helper = self.app / "Contents" / "Helpers" / "stacknest-cli"
        parts = []
        for arch, opts in ((bare_arch, []), (runtime_arch, ["--options", "runtime"])):
            thin = self.tmp / f"thin-{arch}"
            compile_exe(self.tmp / "main.c", thin, archs=["-arch", arch])
            subprocess.run(["codesign", "--force", *opts, "--sign", "-", str(thin)], check=True, capture_output=True)
            parts.append(str(thin))
        subprocess.run(["lipo", "-create", *parts, "-output", str(helper)], check=True, capture_output=True)
        self.assert_rejected(f"hardened runtime flag (runtime) missing ({bare_arch})")

    def test_runtime_missing_on_arm64_slice_only(self):
        self.assert_runtime_missing_on("arm64", "x86_64")

    def test_runtime_missing_on_x86_64_slice_only(self):
        self.assert_runtime_missing_on("x86_64", "arm64")

    def check_with_fake(self, name, script):
        """PATH の先頭に偽の道具 name（bash の script）を置いて check-release-app.sh を走らせる。"""
        fake_bin = self.tmp / "fake-bin"
        fake_bin.mkdir(exist_ok=True)
        (fake_bin / name).write_text("#!/bin/bash\n" + script)
        (fake_bin / name).chmod(0o755)
        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}")
        return self.run_script(CHECK, self.app, "--allow-adhoc", env=env)

    def test_entitlements_read_failure_is_ng(self):
        code, out = self.check_with_fake("codesign", (
            'has_d=0; has_ent=0\n'
            'for a in "$@"; do\n'
            '    [[ "$a" == "-d" ]] && has_d=1\n'
            '    [[ "$a" == "--entitlements" ]] && has_ent=1\n'
            'done\n'
            '[[ $has_d -eq 1 && $has_ent -eq 1 ]] && exit 1\n'
            'exec /usr/bin/codesign "$@"\n'))
        self.assertEqual(code, 1, out)
        self.assertIn("cannot read entitlements", out)

    def test_otool_failure_is_ng(self):
        code, out = self.check_with_fake("otool", "exit 1\n")
        self.assertEqual(code, 1, out)
        self.assertIn("cannot inspect for coverage instrumentation", out)

    def test_nm_failure_is_ng(self):
        code, out = self.check_with_fake("nm", "exit 1\n")
        self.assertEqual(code, 1, out)
        self.assertIn("cannot inspect for coverage instrumentation", out)

    def test_feed_url_changed(self):
        self.edit_info(self.app, SUFeedURL="http://127.0.0.1:8000/appcast.xml")
        self.sign(self.app)
        self.assert_rejected("SUFeedURL")
        code, out = self.check(self.app, "--allow-test-feed")
        self.assertEqual(code, 0, out)

    def test_public_key_changed(self):
        self.edit_info(self.app, SUPublicEDKey="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        self.sign(self.app)
        self.assert_rejected("SUPublicEDKey")
        code, out = self.check(self.app, "--allow-test-feed")
        self.assertEqual(code, 0, out)

    def test_automatic_updates_turned_on(self):
        self.edit_info(self.app, SUAllowsAutomaticUpdates=True)
        self.sign(self.app)
        self.assert_rejected("SUAllowsAutomaticUpdates", "--allow-test-feed")

    def test_package_updates_allowed(self):
        for value in (True, None):
            with self.subTest(value=value):
                self.edit_info(self.app, SUAllowsPackageUpdates=value)
                self.sign(self.app)
                self.assert_rejected("SUAllowsPackageUpdates", "--allow-test-feed")

    def test_signed_feed_not_required(self):
        self.edit_info(self.app, SURequireSignedFeed=None)
        self.sign(self.app)
        self.assert_rejected("SURequireSignedFeed", "--allow-test-feed")

    def test_xpc_service_keys_present(self):
        self.edit_info(self.app, SUEnableDownloaderService=True)
        self.sign(self.app)
        self.assert_rejected("SUEnableDownloaderService", "--allow-test-feed")

    def test_feed_bundle_identifier_present(self):
        self.edit_info(self.app, SURequireFeedBundleIdentifier=True)
        self.sign(self.app)
        self.assert_rejected("SURequireFeedBundleIdentifier", "--allow-test-feed")

    def test_helper_not_universal(self):
        (self.tmp / "thin").mkdir()
        app = make_fake_app(self.tmp / "thin", helper_archs=["-arch", "x86_64"])
        self.sign(app)
        code, out = self.check(app)
        self.assertEqual(code, 1, out)
        self.assertIn("stacknest-cli", out)
        self.assertIn("arm64", out)

    def test_sparkle_parts_not_universal(self):
        for name, needle in (("Sparkle", "Versions/B/Sparkle"), ("Autoupdate", "Autoupdate"),
                             ("Updater", "Updater.app/Contents/MacOS/Updater")):
            with self.subTest(part=name):
                root = self.tmp / f"thin-{name}"
                root.mkdir()
                app = make_fake_app(root, sparkle_archs={name: ["-arch", "x86_64"]})
                self.sign(app)
                code, out = self.check(app)
                self.assertEqual(code, 1, out)
                self.assertIn(f"{needle} lacks arm64", out)

    def test_modified_after_signing(self):
        with open(self.app / "Contents" / "MacOS" / "StackNest", "ab") as f:
            f.write(b"\0")
        self.assert_rejected("verify")

    def test_unsigned_extra_code_in_frameworks(self):
        extra = self.app / "Contents" / "Frameworks" / "libextra.dylib"
        shutil.copyfile(self.app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B" / "Sparkle", extra)
        subprocess.run(["codesign", "--remove-signature", str(extra)], check=True, capture_output=True)
        self.assert_rejected("libextra.dylib")

    def test_foreign_signed_extra_dylib_without_runtime(self):
        # A linker/ad-hoc signed dylib is not Apple-signed, so the anchor-apple exception must not cover it.
        extra = self.app / "Contents" / "Frameworks" / "libforeign.dylib"
        shutil.copy2(self.app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B" / "Sparkle", extra)
        subprocess.run(["codesign", "--force", "--sign", "-", str(extra)], check=True, capture_output=True)
        self.assert_rejected("libforeign.dylib")

    def test_unknown_option(self):
        code, _ = self.run_script(CHECK, self.app, "--bogus")
        self.assertNotEqual(code, 0)


FETCH = RELEASE / "fetch-sparkle-tools.sh"
GOOD_ARCHIVE = b"GOOD-SPARKLE-ARCHIVE"

# Fakes for fetch-sparkle-tools.sh (no network, no real archive). shasum reports the pinned hash only for the
# good archive's bytes; tar "extracts" the three tools as scripts that print "genuine".
FAKE_FETCH = {
    "curl": r"""
import sys, os
open(os.path.join(os.environ["FAKE_LOG"]), "a").write("curl\n")
argv = sys.argv[1:]
open(argv[argv.index("-o") + 1], "wb").write(os.environ["FAKE_DOWNLOAD"].encode())
sys.exit(int(os.environ.get("FAKE_CURL_RC", "0")))
""",
    "shasum": r"""
import sys, hashlib, os
data = open(sys.argv[-1], "rb").read()
h = os.environ["FAKE_PINNED"] if data == b"GOOD-SPARKLE-ARCHIVE" else hashlib.sha256(data).hexdigest()
print(f"{h}  {sys.argv[-1]}")
""",
    "tar": r"""
import sys, os
open(os.environ["FAKE_LOG"], "a").write("tar\n")
argv = sys.argv[1:]
assert argv[0] == "-xJf", argv
assert open(argv[1], "rb").read() == b"GOOD-SPARKLE-ARCHIVE", "extracting an unverified archive"
dest = argv[argv.index("-C") + 1]
os.makedirs(os.path.join(dest, "bin"))
for t in ("generate_keys", "generate_appcast", "sign_update"):
    p = os.path.join(dest, "bin", t)
    open(p, "w").write("#!/bin/sh\necho genuine\n")
    os.chmod(p, 0o755)
""",
}


class FetchSparkleTools(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="fetch-sparkle-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, body in FAKE_FETCH.items():
            (self.bin / name).write_text(f"#!{sys.executable}\n" + body)
            (self.bin / name).chmod(0o755)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.tmpdir = self.tmp / "t"
        self.tmpdir.mkdir()
        self.log = self.tmp / "log"
        self.log.write_text("")
        pinned = re.search(r'^SPARKLE_SHA256="([0-9a-f]{64})"$', FETCH.read_text(), re.M)
        self.assertIsNotNone(pinned)
        self.pinned = pinned.group(1)
        self.cache = self.home / "Library" / "Caches" / "StackNest"

    def run_fetch(self, download=GOOD_ARCHIVE, curl_rc=0):
        env = {"PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(self.home),
               "TMPDIR": str(self.tmpdir), "FAKE_LOG": str(self.log), "FAKE_PINNED": self.pinned,
               "FAKE_DOWNLOAD": download.decode(), "FAKE_CURL_RC": str(curl_rc)}
        return subprocess.run(["/bin/bash", str(FETCH)], capture_output=True, text=True, env=env)

    def calls(self):
        return self.log.read_text().split()

    def test_prints_one_fresh_bin_directory(self):
        r = self.run_fetch()
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertEqual(len(lines), 1, r.stdout)
        out = Path(lines[0])
        self.assertTrue(os.path.realpath(out).startswith(os.path.realpath(self.tmpdir)), out)
        for t in ("generate_keys", "generate_appcast", "sign_update"):
            self.assertEqual(subprocess.run([str(out / t)], capture_output=True, text=True).stdout, "genuine\n")
        self.assertEqual(self.calls(), ["curl", "tar"])
        self.assertEqual((self.cache / "Sparkle-2.11.1.tar.xz").read_bytes(), GOOD_ARCHIVE)

    def test_tampered_extracted_tools_are_not_reused(self):
        first = Path(self.run_fetch().stdout.strip())
        (first / "sign_update").write_text("#!/bin/sh\necho TAMPERED\n")
        # A tree left by an older version of the script at the fixed cache path, also tampered.
        legacy = self.cache / "sparkle-2.11.1" / "bin"
        legacy.mkdir(parents=True, exist_ok=True)
        for t in ("generate_keys", "generate_appcast", "sign_update"):
            (legacy / t).write_text("#!/bin/sh\necho TAMPERED\n")
            (legacy / t).chmod(0o755)
        r = self.run_fetch()
        self.assertEqual(r.returncode, 0, r.stderr)
        second = Path(r.stdout.strip())
        self.assertNotEqual(os.path.realpath(second), os.path.realpath(first))
        self.assertNotEqual(os.path.realpath(second), os.path.realpath(legacy))
        self.assertEqual(subprocess.run([str(second / "sign_update")], capture_output=True, text=True).stdout,
                         "genuine\n")
        self.assertEqual(self.calls(), ["curl", "tar", "tar"])      # the verified archive is kept, not re-fetched

    def test_tampered_cached_archive_is_fetched_again(self):
        self.cache.mkdir(parents=True)
        (self.cache / "Sparkle-2.11.1.tar.xz").write_bytes(b"TAMPERED")
        r = self.run_fetch()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.calls(), ["curl", "tar"])

    def test_download_with_a_wrong_hash_is_not_extracted(self):
        r = self.run_fetch(download=b"EVIL")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        self.assertEqual(self.calls(), ["curl"])
        self.assertIn("sha256 mismatch", r.stderr)

    def test_failed_download_leaves_no_temp_file(self):
        # A failed download (curl exits 22 after writing part of the file) and a download with the wrong
        # hash must not leave Sparkle-*.?????? files in the cache.
        for label, kwargs in (("curl 22", {"download": b"PARTIAL", "curl_rc": 22}),
                              ("sha256 mismatch", {"download": b"EVIL"})):
            with self.subTest(label):
                self.setUp()
                r = self.run_fetch(**kwargs)
                self.assertNotEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout, "")
                self.assertEqual(self.calls(), ["curl"])
                left = sorted(p.name for p in self.cache.glob("Sparkle-*.??????"))
                self.assertEqual(left, [], r.stderr)
                self.assertFalse((self.cache / "Sparkle-2.11.1.tar.xz").exists())
                self.assertIn("removed", r.stderr)


FETCH_LIBARCHIVE = RELEASE.parent / "fetch-libarchive-headers.sh"
LIBARCHIVE_TABLE = RELEASE.parent / "libarchive-headers.sha256"
CARCHIVE = RELEASE.parents[1] / "Sources" / "ArchiveAdapter" / "Carchive"
LIBARCHIVE_VERSION_SWIFT = RELEASE.parents[1] / "Sources" / "ArchiveAdapter" / "LibarchiveVersion.swift"
LIBARCHIVE_HEADERS = ("archive.h", "archive_entry.h")

# Fakes for fetch-libarchive-headers.sh. cc "builds" a probe that prints the version the test chose;
# curl serves the file named like the URL's last component from FAKE_SERVED and logs the URL.
FAKE_LIBARCHIVE = {
    "cc": r"""
import sys, os
argv = sys.argv[1:]
out = argv[argv.index("-o") + 1]
open(out, "w").write("#!/bin/sh\necho " + os.environ["FAKE_RUNTIME_VERSION"] + "\n")
os.chmod(out, 0o755)
""",
    "curl": r"""
import sys, os, shutil
argv = sys.argv[1:]
url = [a for a in argv if a.startswith("https://")][0]
open(os.environ["FAKE_LOG"], "a").write(url + "\n")
src = os.path.join(os.environ["FAKE_SERVED"], url.rsplit("/", 1)[1])
if not os.path.exists(src):
    sys.exit(22)
shutil.copyfile(src, argv[argv.index("-o") + 1])
""",
}


def fake_header(version, name, extra=""):
    return f"/* fake {name} */\n#define\tARCHIVE_VERSION_NUMBER {version}\n{extra}".encode()


class FetchLibarchiveHeaders(unittest.TestCase):
    """fetch-libarchive-headers.sh を一時のツリーで動かす（本物の vendor/ にもネットワークにも触れない）。

    表は試験が一時のツリーに書く架空の版（v9.8.7）のものを使う。CI ではこの試験が
    vendor/ を取る前に走るので、本物のヘッダに頼らない。本物の表は test_repo_table_is_well_formed で見る。
    """

    VERSION = "9008007"
    TAG = "v9.8.7"

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="fetch-libarchive-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.root = self.tmp / "repo"
        scripts = self.root / "Scripts"
        scripts.mkdir(parents=True)
        shutil.copy2(FETCH_LIBARCHIVE, scripts / FETCH_LIBARCHIVE.name)
        self.script = scripts / FETCH_LIBARCHIVE.name
        self.table = scripts / LIBARCHIVE_TABLE.name
        self.carchive = self.root / "Sources" / "ArchiveAdapter" / "Carchive"
        self.carchive.mkdir(parents=True)
        shutil.copy2(CARCHIVE / "Carchive.h", self.carchive / "Carchive.h")
        shutil.copy2(LIBARCHIVE_VERSION_SWIFT, self.carchive.parent / "LibarchiveVersion.swift")
        self.vendor = self.carchive / "vendor"
        self.vendor.mkdir()
        for h in LIBARCHIVE_HEADERS:
            (self.vendor / h).write_bytes(fake_header("9008006", h))
        self.pinned = {h: fake_header(self.VERSION, h) for h in LIBARCHIVE_HEADERS}
        self.table.write_text(
            "# test table\n"
            + "".join(f"{self.TAG} {h} {hashlib.sha256(b).hexdigest()}\n" for h, b in self.pinned.items()))
        self.served = self.tmp / "served"
        self.served.mkdir()
        self.serve(self.pinned)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, body in FAKE_LIBARCHIVE.items():
            (self.bin / name).write_text(f"#!{sys.executable}\n" + body)
            (self.bin / name).chmod(0o755)
        self.tmpdir = self.tmp / "t"
        self.tmpdir.mkdir()
        self.log = self.tmp / "log"
        self.log.write_text("")

    def serve(self, headers):
        for h, b in headers.items():
            (self.served / h).write_bytes(b)

    def vendor_state(self):
        return {p.name: p.read_bytes() for p in sorted(self.vendor.iterdir())}

    def run_fetch(self, runtime_version=None):
        env = {"PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(self.tmp),
               "TMPDIR": str(self.tmpdir), "FAKE_LOG": str(self.log), "FAKE_SERVED": str(self.served),
               "FAKE_RUNTIME_VERSION": runtime_version or self.VERSION}
        return subprocess.run(["/bin/bash", str(self.script)], capture_output=True, text=True, env=env)

    def urls(self):
        return self.log.read_text().split()

    def assert_stopped_without_change(self, r, before):
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("エラー:", r.stderr)
        self.assertEqual(self.vendor_state(), before)
        left = sorted(p.name for p in self.carchive.iterdir() if p.name.startswith("vendor."))
        self.assertEqual(left, [])

    def test_matching_hash_installs(self):
        r = self.run_fetch()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.vendor_state(), self.pinned)
        self.assertEqual(self.urls(), [
            f"https://raw.githubusercontent.com/libarchive/libarchive/{self.TAG}/libarchive/{h}"
            for h in LIBARCHIVE_HEADERS])

    def test_header_hash_mismatch_stops(self):
        for bad in LIBARCHIVE_HEADERS:
            with self.subTest(bad=bad):
                self.setUp()
                served = dict(self.pinned)
                # Same ARCHIVE_VERSION_NUMBER, different bytes: only the hash can tell.
                served[bad] = fake_header(self.VERSION, bad, "int injected;\n")
                self.serve(served)
                before = self.vendor_state()
                r = self.run_fetch()
                self.assert_stopped_without_change(r, before)
                self.assertIn(bad, r.stderr)

    def test_unknown_version_stops(self):
        for label, vendor_version in (("fetch path", "9008006"), ("already-matching path", "9008008")):
            with self.subTest(label):
                self.setUp()
                for h in LIBARCHIVE_HEADERS:
                    (self.vendor / h).write_bytes(fake_header(vendor_version, h))
                    (self.served / h).write_bytes(fake_header("9008008", h))
                before = self.vendor_state()
                r = self.run_fetch("9008008")
                self.assert_stopped_without_change(r, before)
                self.assertIn("v9.8.8", r.stderr)
                self.assertEqual(self.urls(), [])

    def test_already_matching_vendor_with_wrong_content_stops(self):
        for bad in LIBARCHIVE_HEADERS:
            with self.subTest(bad=bad):
                self.setUp()
                for h in LIBARCHIVE_HEADERS:
                    (self.vendor / h).write_bytes(self.pinned[h])
                (self.vendor / bad).write_bytes(fake_header(self.VERSION, bad, "int injected;\n"))
                before = self.vendor_state()
                r = self.run_fetch()
                self.assert_stopped_without_change(r, before)
                self.assertIn(bad, r.stderr)
                self.assertEqual(self.urls(), [])

    def test_already_matching_vendor_with_pinned_content_does_nothing(self):
        self.serve({h: b"" for h in LIBARCHIVE_HEADERS})
        for h in LIBARCHIVE_HEADERS:
            (self.vendor / h).write_bytes(self.pinned[h])
        r = self.run_fetch()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("既に", r.stdout)
        self.assertEqual(self.vendor_state(), self.pinned)
        self.assertEqual(self.urls(), [])

    def test_repo_table_is_well_formed(self):
        rows = [ln.split() for ln in LIBARCHIVE_TABLE.read_text().splitlines()
                if ln.strip() and not ln.lstrip().startswith("#")]
        self.assertTrue(rows)
        seen = {}
        for row in rows:
            with self.subTest(row=row):
                self.assertEqual(len(row), 3)
                tag, header, digest = row
                self.assertRegex(tag, r"^v[0-9]+\.[0-9]+\.[0-9]+$")
                self.assertIn(header, LIBARCHIVE_HEADERS)
                self.assertRegex(digest, r"^[0-9a-f]{64}$")
                self.assertNotIn((tag, header), seen)
                seen[(tag, header)] = digest
        for tag in {t for t, _ in seen}:
            for h in LIBARCHIVE_HEADERS:
                self.assertIn((tag, h), seen)
        # Where the real vendor/ exists (a developer's Mac), its headers must be the pinned ones.
        vendor = CARCHIVE / "vendor"
        for h in LIBARCHIVE_HEADERS:
            path = vendor / h
            if not path.exists():
                continue
            m = re.search(rb"^#define\s+ARCHIVE_VERSION_NUMBER\s+([0-9]+)", path.read_bytes(), re.M)
            if not m:
                continue
            v = int(m.group(1))
            tag = f"v{v // 1000000}.{(v // 1000) % 1000}.{v % 1000}"
            if (tag, h) in seen:
                with self.subTest(vendor=h):
                    self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), seen[(tag, h)])


class CurlIsHttpsOnly(unittest.TestCase):
    def test_every_curl_is_https_only(self):
        scripts = sorted(RELEASE.glob("*.sh")) + [RELEASE.parent / "fetch-libarchive-headers.sh"]
        found = 0
        for script in scripts:
            # Join continuation lines, then look at every non-comment command line that runs curl.
            joined = re.sub(r"\\\n", " ", script.read_text())
            for line in joined.splitlines():
                if line.lstrip().startswith("#") or not re.search(r"\bcurl ", line):
                    continue
                found += 1
                with self.subTest(script=script.name, line=line.strip()):
                    self.assertIn("--proto '=https'", line)
                    self.assertIn("--proto-redir '=https'", line)
        self.assertGreaterEqual(found, 4)


class ReleaseBuildsUseG70Flags(unittest.TestCase):
    """Scripts/ の下の Release ビルドは、計測を切り、固定した版だけを使う（G70）。"""

    def test_every_release_build_has_coverage_off_and_pinned_versions(self):
        scripts = sorted(RELEASE.parent.rglob("*.sh"))
        found = 0
        for script in scripts:
            # Join continuation lines, then look at every non-comment command line.
            joined = re.sub(r"\\\n", " ", script.read_text())
            lines = [ln for ln in joined.splitlines() if not ln.lstrip().startswith("#")]
            for line in lines:
                if re.search(r"\bxcodebuild\b", line) and "-configuration Release" in line:
                    found += 1
                    with self.subTest(script=script.name, line=line.strip()):
                        self.assertIn("CLANG_COVERAGE_MAPPING=NO", line)
                        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", line)
                if re.search(r"\bswift build\b", line) and re.search(r"-c release\b", line):
                    found += 1
                    with self.subTest(script=script.name, line=line.strip()):
                        self.assertIn("--only-use-versions-from-resolved-file", line)
            gen = [i for i, ln in enumerate(lines) if re.search(r"\bxcodegen generate\b", ln)]
            if gen:
                found += 1
                with self.subTest(script=script.name, check="install-app-package-resolved after xcodegen"):
                    after = [i for i, ln in enumerate(lines) if "install-app-package-resolved.sh" in ln]
                    self.assertTrue(any(i > gen[-1] for i in after))
        self.assertGreaterEqual(found, 1)


def tearDownModule():
    for cached in _CACHE.values():
        shutil.rmtree(cached.parent, True)


if __name__ == "__main__":
    unittest.main()
