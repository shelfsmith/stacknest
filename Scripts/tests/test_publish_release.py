"""Scripts/release/publish-release.sh の試験（偽のコマンドで動かし、GitHub にもキーチェーンにも触れない）。

偽物の置き方（2 通りを使い分ける）:
  - PATH の先頭の偽物: gh・curl・security・sleep と、Sparkle の generate_appcast（偽の SPARKLE_BIN に置く）。
    PATH は「偽物の bin:/usr/bin:/bin:/usr/sbin:/sbin」だけにして、本物の gh（/usr/local/bin や
    /opt/homebrew/bin にある）へ落ちないようにする。
  - スクリプトがパスで呼ぶ部品（Scripts/gh-guarded.sh・Scripts/release/check-release-app.sh・
    Scripts/release/fetch-sparkle-tools.sh）: publish-release.sh を一時の Scripts/release/ に写し、その隣に
    偽物を置く。本番のスクリプトには差し替えの環境変数を設けない（番人を外す道を作らない）。
隣の release-notes.py（HTML を作るだけ）は本物を写す。
偽の gh-guarded.sh は STACKNEST_FAKE_GUARDED=1 を付けて偽の gh を呼ぶ。偽の gh はすべての呼び出しを
calls.jsonl に記録するので、書き込みが番人を通ったかを確かめられる。

  python3 -m unittest Scripts/tests/test_publish_release.py
"""

import json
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

SCRIPT = Path(__file__).resolve().parents[1] / "release" / "publish-release.sh"
NOTES_SCRIPT = SCRIPT.parent / "release-notes.py"
REPO = "shelfsmith/stacknest"
FEED = f"https://github.com/{REPO}/releases/latest/download/appcast.xml"
PY = sys.executable

CHANGELOG = """# Changelog

## [0.19.0-rc.1] - 2026-12-20 — 試し

### Added

- 試しの版です。

## [0.18.0] - 2026-12-10 — アップデートの確認（Phase G69）

> アプリの中から新しい版を確かめられるようにした版です。

### Added

- **アップデートの確認**ができるようになりました（`設定 ▸ 一般`）。
  続きの行です & <b>タグ</b> は文字のまま。
  - 入れ子の項目と [GitHub](https://github.com/shelfsmith/stacknest) へのリンク。
- 危ないリンク [これ](javascript:alert(1)) は文字だけ残す。<script>alert(1)</script>
- JavaScript: 本文の中の語としては使ってよい。

[0.18.0]: https://github.com/shelfsmith/stacknest/releases/tag/v0.18.0

## [0.17.1] - 2026-10-19 — 前の版

- 前の版の項目。
"""

CHANGELOG_EN = """# Changelog

## [0.18.0] - 2026-12-10 — Update checks (Phase G69)

### Added

- **Update checks** from inside the app (`Settings ▸ General`). <i>escaped</i>

## [0.17.1] - 2026-10-19 — Previous

- Previous English item.
"""

PUBKEY = "TESTPUBLICKEY0000000000000000000000000000000="
COMMIT = "1234567890abcdef1234567890abcdef12345678"       # the tag's commit (local and on GitHub)
TAG_OBJECT = "fedcba0987654321fedcba0987654321fedcba09"   # an annotated tag object pointing at COMMIT

# ---------------------------------------------------------------------------------------------
# Fakes. Each is a small Python program; all of them log to $FAKE_STATE/calls.jsonl.

FAKE_COMMON = r'''
import json, os, sys, shutil
STATE = os.environ["FAKE_STATE"]
SC = json.load(open(os.path.join(STATE, "scenario.json")))
def log(name):
    with open(os.path.join(STATE, "calls.jsonl"), "a") as f:
        f.write(json.dumps({"cmd": name, "argv": sys.argv[1:], "cwd": os.getcwd(),
                            "guarded": os.environ.get("STACKNEST_FAKE_GUARDED") == "1"}) + "\n")
def flag(argv, name):
    """Value after an option (e.g. --dir X), or None."""
    return argv[argv.index(name) + 1] if name in argv else None
'''

FAKE_GH = FAKE_COMMON + r'''
import hashlib
argv = sys.argv[1:]
log("gh")
tag = SC["tag"]
RELS = os.path.join(STATE, "releases.json")
def rels():
    return json.load(open(RELS))
def save(rs):
    json.dump(rs, open(RELS, "w"))
def asset_file(name):
    for d in ("uploaded", "assets"):
        p = os.path.join(STATE, d, name)
        if os.path.exists(p):
            return p
    return None
def as_json(r):
    # digest_override / omit_digest: the published release; draft_digest_override / omit_draft_digest: drafts.
    # omit_digest also drops the digests of drafts.
    out = dict(r, assets=[])
    draft = r["draft"]
    override = SC.get("draft_digest_override" if draft else "digest_override", {})
    omit = SC.get("omit_digest") or (draft and SC.get("omit_draft_digest"))
    for n in r["assets"]:
        a = {"name": n}
        f = asset_file(n)
        if not omit:
            a["digest"] = override.get(
                n, "sha256:" + hashlib.sha256(open(f, "rb").read()).hexdigest() if f else None)
        out["assets"].append(a)
    if not draft:
        out["id"] = SC.get("published_id_override", out["id"])
        out["tag_name"] = SC.get("published_tag_override", out["tag_name"])
    return out
def bump(name):
    p = os.path.join(STATE, "count-" + name)
    n = int(open(p).read()) + 1 if os.path.exists(p) else 1
    open(p, "w").write(str(n))
    return n
def jq():
    return flag(argv, "--jq")
if argv[:2] == ["api", "user"]:
    print(SC["login"]); sys.exit(0)
if argv[0] == "api":
    ep = next(a for a in argv[1:] if not a.startswith("-") and a != jq() and a != flag(argv, "-H"))
    if ep == f"repos/{SC['repo']}/releases":
        assert "--paginate" in argv, argv
        rs = rels()
        if jq() == f'.[] | select(.tag_name == "{tag}") | "\\(.id) \\(.draft)"':
            n = bump("list")
            for r in rs:
                if r["tag_name"] == tag:
                    rid = r["id"]
                    if r["draft"] and SC.get("draft_id_changes") and n > 1:
                        rid = 7777           # the draft was replaced by another one with the same tag
                    print(f"{rid} {'true' if r['draft'] else 'false'}")
            sys.exit(0)
        if jq() == ".[] | select(.draft == false) | .assets[].name":
            for r in rs:
                if not r["draft"]:
                    for n in r["assets"]:
                        print(n)
            sys.exit(0)
    if ep.startswith(f"repos/{SC['repo']}/releases/tags/"):
        assert jq() is None, argv
        if bump("tags-read") <= SC.get("tags_read_failures", 0):
            sys.stderr.write("gh: HTTP 502\n"); sys.exit(1)
        want = ep.rsplit("/", 1)[1]
        for r in rels():
            if r["tag_name"] == want and not r["draft"]:      # drafts are not served by tag
                print(json.dumps(as_json(r))); sys.exit(0)
        sys.stderr.write("gh: Not Found (HTTP 404)\n"); sys.exit(1)
    if ep.startswith(f"repos/{SC['repo']}/releases/") and ep.rsplit("/", 1)[1].isdigit():
        assert jq() is None, argv
        rid = int(ep.rsplit("/", 1)[1])
        n = bump("id-read")
        for r in rels():
            if r["id"] == rid:
                if r["draft"] and n >= SC.get("asset_added_on_draft_read", 10**9):
                    r = dict(r, assets=r["assets"] + ["StackNest.dmg"])     # attached after the first read
                print(json.dumps(as_json(r))); sys.exit(0)
        sys.stderr.write("gh: Not Found (HTTP 404)\n"); sys.exit(1)
    if ep == f"repos/{SC['repo']}/releases/latest":
        latest = open(os.path.join(STATE, "latest_tag")).read()
        if jq() == ".tag_name":
            print(latest); sys.exit(0)
    # Read only at the tag's commit (a tag name could be moved between the checks and the read).
    if ep == f"repos/{SC['repo']}/contents/CHANGELOG.md?ref={SC['commit']}":
        assert flag(argv, "-H") == "Accept: application/vnd.github.raw", argv
        sys.stdout.write(SC["changelog"]); sys.exit(0)
    if ep == f"repos/{SC['repo']}/contents/CHANGELOG.en.md?ref={SC['commit']}":
        assert flag(argv, "-H") == "Accept: application/vnd.github.raw", argv
        sys.stdout.write(SC["changelog_en"]); sys.exit(0)
    # The tag on GitHub: a ref, then (for an annotated tag) the tag objects down to the commit.
    if ep == f"repos/{SC['repo']}/git/ref/tags/{tag}":
        assert jq() == '.object.type + " " + .object.sha', jq()
        if SC["remote_ref"] is None:
            sys.stderr.write("gh: Not Found (HTTP 404)\n"); sys.exit(1)
        print(" ".join(SC["remote_ref"])); sys.exit(0)
    if ep.startswith(f"repos/{SC['repo']}/git/tags/"):
        assert jq() == '.object.type + " " + .object.sha', jq()
        print(" ".join(SC["tag_objects"][ep.rsplit("/", 1)[1]])); sys.exit(0)
    sys.stderr.write(f"fake gh: unhandled api call {argv}\n"); sys.exit(99)
if argv[:2] == ["release", "download"]:
    assert argv[2] == tag and flag(argv, "--repo") == SC["repo"], argv
    dest = flag(argv, "--dir") or "."
    pats = [argv[i + 1] for i, a in enumerate(argv) if a == "--pattern"]
    for p in pats:
        src = os.path.join(STATE, "assets", p)
        if not os.path.exists(src):
            sys.stderr.write(f"no asset {p}\n"); sys.exit(1)
        shutil.copy(src, os.path.join(dest, p))
    sys.exit(0)
if argv[:2] == ["attestation", "verify"]:
    sys.exit(SC["attest_rc"])
if argv[:2] == ["release", "upload"]:
    os.makedirs(os.path.join(STATE, "uploaded"), exist_ok=True)
    rs = rels()
    draft = next(r for r in rs if r["tag_name"] == tag and r["draft"])
    for a in argv[3:]:
        if not a.startswith("-") and a != flag(argv, "--repo"):
            shutil.copy(os.path.join(os.getcwd(), a), os.path.join(STATE, "uploaded", os.path.basename(a)))
            if os.path.basename(a) not in draft["assets"]:
                draft["assets"].append(os.path.basename(a))
    save(rs)
    sys.exit(0)
if argv[:2] == ["release", "edit"]:
    if "--draft=false" in argv:
        rs = rels()
        for r in rs:
            if r["tag_name"] == tag and r["draft"]:
                r["draft"] = False
                r["assets"] += SC.get("assets_added_at_publish", [])
        save(rs)
    if "--draft=false" in argv and "--latest" in argv:
        open(os.path.join(STATE, "latest_tag"), "w").write(tag)
        up = os.path.join(STATE, "uploaded", "appcast.xml")
        served = os.path.join(STATE, "served-appcast.xml")
        if os.path.exists(up):
            shutil.copy(up, served)
            open(os.path.join(STATE, "stale-left"), "w").write(str(SC.get("stale_feed_reads", 0)))
            if SC.get("corrupt_after_publish"):
                with open(served, "a") as f:
                    f.write("<!-- changed -->\n")
        elif os.path.exists(served):
            os.remove(served)
    sys.exit(0)
sys.stderr.write(f"fake gh: unhandled {argv}\n"); sys.exit(99)
'''

FAKE_CURL = FAKE_COMMON + r'''
argv = sys.argv[1:]
log("curl")
out = flag(argv, "-o")
url = argv[-1]
fmt = flag(argv, "-w")
if url != SC["feed"]:
    sys.stderr.write(f"fake curl: unexpected url {url}\n"); sys.exit(6)
served = os.path.join(STATE, "served-appcast.xml")
if SC.get("feed_network_error"):
    sys.stderr.write("curl: (6) Could not resolve host\n"); sys.exit(6)
stale = os.path.join(STATE, "stale-left")
left = int(open(stale).read()) if os.path.exists(served) and os.path.exists(stale) else 0
if left > 0:
    # GitHub keeps redirecting releases/latest to the previous release for a while after publishing.
    open(stale, "w").write(str(left - 1))
    open(out, "w").write("Not Found"); code = "404"
elif os.path.exists(served):
    shutil.copy(served, out); code = "200"
else:
    open(out, "w").write("Not Found"); code = "404"
if fmt:
    sys.stdout.write(fmt.replace("%{http_code}", code))
sys.exit(0)
'''

FAKE_GIT = FAKE_COMMON + r'''
argv = sys.argv[1:]
log("git")
# Only: git -C <repo root> rev-parse --verify --quiet refs/tags/<tag>^{commit}
assert argv[0] == "-C" and argv[2:5] == ["rev-parse", "--verify", "--quiet"], argv
assert argv[5] == f"refs/tags/{SC['tag']}^{{commit}}", argv
if SC["local_commit"] is None:
    sys.exit(1)
print(SC["local_commit"])
'''

FAKE_SECURITY = FAKE_COMMON + r'''
log("security")
sys.exit(SC["keychain_rc"])
'''

FAKE_SLEEP = FAKE_COMMON + r'''
log("sleep")
'''

FAKE_CHECK_APP = FAKE_COMMON + r'''
log("check-release-app")
assert len(sys.argv) == 2, sys.argv           # no --allow-* options
assert "STACKNEST_TEST_DR_FILE" not in os.environ, "the test-only DR override reached check-release-app"
assert os.path.isdir(os.path.join(sys.argv[1], "Contents")), sys.argv
sys.exit(SC["check_rc"])
'''

FAKE_FETCH_TOOLS = FAKE_COMMON + r'''
log("fetch-sparkle-tools")
print(os.path.join(STATE, "sparkle-bin"))
'''

FAKE_GENERATE_APPCAST = FAKE_COMMON + r'''
import plistlib, re, zipfile
argv = sys.argv[1:]
log("generate_appcast")
d = argv[-1]
inp = os.path.join(d, "appcast.xml")
rec = {"files": sorted(os.listdir(d)), "input": open(inp).read() if os.path.exists(inp) else None}
json.dump(rec, open(os.path.join(STATE, "generate_appcast.json"), "w"))
zips = [f for f in os.listdir(d) if f.endswith(".zip")]
assert len(zips) == 1, zips
z = zips[0]
with zipfile.ZipFile(os.path.join(d, z)) as zf:
    info = plistlib.loads(zf.read("StackNest.app/Contents/Info.plist"))
html_path = os.path.join(d, z[:-4] + ".html")
notes = open(html_path).read() if os.path.exists(html_path) else ""
for old_text, new_text in SC.get("ga_notes_replace", []):
    assert old_text in notes, old_text
    notes = notes.replace(old_text, new_text, 1)
prefix = flag(argv, "--download-url-prefix") or ""
full = flag(argv, "--full-release-notes-url")
length = os.path.getsize(os.path.join(d, z))
old = re.findall(r"<item>.*?</item>", rec["input"] or "", re.S)
item = (f"<item><title>{info['CFBundleShortVersionString']}</title>"
        + (f"<sparkle:fullReleaseNotesLink>{full}</sparkle:fullReleaseNotesLink>" if full else "")
        + f"<sparkle:version>{info['CFBundleVersion']}</sparkle:version>"
        + f"<sparkle:shortVersionString>{info['CFBundleShortVersionString']}</sparkle:shortVersionString>"
        + f"<description><![CDATA[{notes}]]></description>"
        + f'<enclosure url="{prefix}{z}" length="{SC.get("ga_length_delta", 0) + length}" '
        + 'type="application/octet-stream" sparkle:edSignature="FAKESIG=="/></item>')
xml = ('<?xml version="1.0" standalone="yes"?>\n'
       '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">'
       '<channel><title>StackNest</title>' + item + "".join(old) + "</channel></rss>\n")
if not SC.get("ga_unsigned"):
    xml += "<!-- sparkle-signatures:\nedSignature: FAKEFEEDSIG==\nlength: 1\n-->\n"
open(inp, "w").write(xml)
sys.stderr.write("FAKE-GENERATE-APPCAST-RAN\n")
'''

FAKE_GENERATE_KEYS = FAKE_COMMON + r'''
log("generate_keys")
sys.stderr.write("FAKE-GENERATE-KEYS-RAN\n")
print(SC["keychain_pubkey"])
'''

FAKE_SIGN_UPDATE = FAKE_COMMON + r'''
argv = sys.argv[1:]
log("sign_update")
assert "--verify" in argv and flag(argv, "--account") == "stacknest", argv
path = argv[-1]
which = "prev" if os.path.basename(path) == "prev-appcast.xml" else "new"
if SC.get("verify_fail") == which:
    sys.stderr.write("Error: failed to pass signing verification.\n"); sys.exit(1)
'''

FAKE_GUARD = r'''#!/bin/bash
# Fake Scripts/gh-guarded.sh: refuse like the real one when the account differs, then call gh marked as guarded.
set -euo pipefail
echo "{\"cmd\": \"gh-guarded\", \"argv\": \"$*\"}" >> "$FAKE_STATE/calls.jsonl"
[ "$(gh api user --jq .login)" = "shelfsmith" ] || { echo "fake guard: wrong account" >&2; exit 1; }
STACKNEST_FAKE_GUARDED=1 exec gh "$@"
'''


def appcast(items):
    """Published appcast with the given (build, short) items, newest first."""
    body = "".join(
        f"<item><title>{s}</title><sparkle:version>{b}</sparkle:version>"
        f"<sparkle:shortVersionString>{s}</sparkle:shortVersionString>"
        f'<enclosure url="https://github.com/{REPO}/releases/download/v{s}/StackNest-v{s}.zip" '
        f'length="10" type="application/octet-stream" sparkle:edSignature="OLD=="/></item>'
        for b, s in items)
    return ('<?xml version="1.0" standalone="yes"?>\n'
            '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">'
            f"<channel><title>StackNest</title>{body}</channel></rss>\n"
            "<!-- sparkle-signatures:\nedSignature: OLDFEED==\nlength: 1\n-->\n")


def changelogs(versions):
    """CHANGELOG.md and CHANGELOG.en.md with one small section per version."""
    return {key: "# Changelog\n\n" + "".join(f"## [{v}] - x\n\n- {item} {v}.\n\n" for v in versions)
            for key, item in (("changelog", "項目"), ("changelog_en", "Item"))}


class PublishReleaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="publish-release-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)       # also covers setUp() re-run inside subtests
        self.state = self.tmp / "state"
        self.state.mkdir()
        (self.state / "assets").mkdir()
        self.root = self.tmp / "repo"
        rel = self.root / "Scripts" / "release"
        rel.mkdir(parents=True)
        if SCRIPT.exists():
            shutil.copy(SCRIPT, rel / "publish-release.sh")
        if NOTES_SCRIPT.exists():
            shutil.copy(NOTES_SCRIPT, rel / "release-notes.py")
        self.script = rel / "publish-release.sh"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        sparkle = self.state / "sparkle-bin"
        sparkle.mkdir()
        self.home = self.tmp / "home"
        (self.home / "Library" / "Keychains").mkdir(parents=True)
        self.tmpdir = self.tmp / "tmpdir"
        self.tmpdir.mkdir()

        def py(path, body):
            path.write_text(f"#!{PY}\n" + body)
            path.chmod(0o755)
        py(self.bin / "gh", FAKE_GH)
        py(self.bin / "curl", FAKE_CURL)
        py(self.bin / "git", FAKE_GIT)
        py(self.bin / "security", FAKE_SECURITY)
        py(self.bin / "sleep", FAKE_SLEEP)
        py(sparkle / "generate_appcast", FAKE_GENERATE_APPCAST)
        py(sparkle / "generate_keys", FAKE_GENERATE_KEYS)
        py(sparkle / "sign_update", FAKE_SIGN_UPDATE)
        (rel / "sparkle-public-key.txt").write_text(PUBKEY + "\n")
        py(rel / "check-release-app.sh", FAKE_CHECK_APP)
        py(rel / "fetch-sparkle-tools.sh", FAKE_FETCH_TOOLS)
        guard = self.root / "Scripts" / "gh-guarded.sh"
        guard.write_text(FAKE_GUARD)
        guard.chmod(0o755)

    # -- scenario -----------------------------------------------------------------------------

    def scenario(self, tag="v0.18.0", short=None, build="19", prev=((18, "0.17.1"),), **over):
        """Write the fakes' scenario and the draft's assets; return the scenario dict."""
        short = short if short is not None else tag[1:]
        sc = {
            "tag": tag, "repo": REPO, "feed": FEED, "login": "shelfsmith", "releases": [True],
            "attest_rc": 0, "check_rc": 0, "keychain_rc": 0, "latest_assets": ["StackNest-v0.17.1.zip"],
            "changelog": CHANGELOG, "changelog_en": CHANGELOG_EN, "keychain_pubkey": PUBKEY,
            "commit": COMMIT, "local_commit": COMMIT, "remote_ref": ["tag", TAG_OBJECT],
            "tag_objects": {TAG_OBJECT: ["commit", COMMIT]},
        }
        sc.update(over)
        (self.state / "latest_tag").write_text("v0.17.1")
        if prev:
            (self.state / "served-appcast.xml").write_text(appcast(prev))
            sc["latest_assets"] = sc["latest_assets"] + ["appcast.xml"]
        (self.state / "scenario.json").write_text(json.dumps(sc))
        zip_name = f"StackNest-{tag}.zip"
        # Releases on GitHub: the previous stable release (Latest), any extra ones, and this tag's releases
        # (drafts carry the zip and its checksum, plus any extra assets of the scenario).
        rels = [{"id": 900, "tag_name": "v0.17.1", "draft": False, "assets": sc["latest_assets"]}]
        rels += sc.get("other_releases", [])
        for i, draft in enumerate(sc["releases"]):
            rels.append({"id": 1000 + i, "tag_name": tag, "draft": draft,
                         "assets": [zip_name, f"{zip_name}.sha256"] + sc.get("extra_draft_assets", [])})
        (self.state / "releases.json").write_text(json.dumps(rels))
        # The draft's zip: StackNest.app with the given versions.
        work = self.tmp / "zipwork"
        app = work / "StackNest.app" / "Contents"
        app.mkdir(parents=True)
        with open(app / "Info.plist", "wb") as f:
            plistlib.dump({"CFBundleShortVersionString": short, "CFBundleVersion": build,
                           "CFBundleIdentifier": "app.shelfsmith.stacknest"}, f)
        zip_path = self.state / "assets" / zip_name
        subprocess.run(["ditto", "-c", "-k", "--keepParent", str(work / "StackNest.app"), str(zip_path)],
                       check=True)
        digest = subprocess.run(["shasum", "-a", "256", str(zip_path)], capture_output=True, text=True,
                                check=True).stdout.split()[0]
        (self.state / "assets" / f"{zip_name}.sha256").write_text(f"{digest}  {zip_name}\n")
        self.zip_path = zip_path
        return sc

    def run_script(self, tag="v0.18.0", **extra_env):
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(self.home), "TMPDIR": str(self.tmpdir), "FAKE_STATE": str(self.state),
            "LANG": "en_US.UTF-8", **extra_env,
        }
        return subprocess.run(["/bin/bash", str(self.script), tag], capture_output=True, text=True,
                              env=env, cwd=str(self.tmp))

    def calls(self, cmd=None):
        p = self.state / "calls.jsonl"
        rows = [json.loads(line) for line in p.read_text().splitlines()] if p.exists() else []
        return [r for r in rows if cmd is None or r["cmd"] == cmd]

    def gh_calls(self, *prefix):
        return [c for c in self.calls("gh") if c["argv"][:len(prefix)] == list(prefix)]

    def writes(self):
        """gh calls that change GitHub."""
        out = []
        for c in self.calls("gh"):
            a = c["argv"]
            if a[:1] == ["release"] and a[1:2] and a[1] in ("create", "edit", "upload", "delete", "delete-asset"):
                out.append(c)
            elif a[:1] == ["api"] and any(x in a for x in ("-X", "--method", "-f", "-F", "--field", "--input")):
                out.append(c)
        return out

    def assertRefusedWithoutWrites(self, r):
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)        # a deliberate refusal, not a crash
        self.assertEqual(self.writes(), [], r.stderr)

    # -- refusals -----------------------------------------------------------------------------

    def test_script_exists_and_is_executable(self):
        self.assertTrue(SCRIPT.exists(), SCRIPT)
        self.assertTrue(os.access(SCRIPT, os.X_OK))

    def test_refusesBadTag(self):
        self.scenario()
        for bad in ("0.18.0", "v0.18", "v0.18.0;rm", "v0.18.0 x", "../v0.18.0"):
            r = self.run_script(bad)
            self.assertEqual(r.returncode, 2, bad)
        self.assertEqual(self.calls("gh"), [])

    def test_refusesWhenNotShelfsmith(self):
        self.scenario(login="someone-else")
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertEqual(self.writes(), [])
        self.assertEqual(self.gh_calls("release", "download"), [])
        self.assertIn("shelfsmith", r.stderr)

    def test_refusesWhenKeychainLocked(self):
        self.scenario(keychain_rc=36)
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("security unlock-keychain", r.stderr)
        self.assertIn("login.keychain-db", r.stderr)
        sec = self.calls("security")
        self.assertEqual(sec[0]["argv"][0], "show-keychain-info")
        self.assertEqual(self.gh_calls("release", "download"), [])

    def test_refusesWhenNoDraft(self):
        self.scenario(releases=[])
        self.assertRefusedWithoutWrites(self.run_script())
        self.assertEqual(self.gh_calls("release", "download"), [])

    def test_refusesWhenMultipleDrafts(self):
        self.scenario(releases=[True, True])
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertEqual(self.gh_calls("release", "download"), [])
        self.assertIn("2", r.stderr)

    def test_refusesWhenTagAlreadyPublished(self):
        self.scenario(releases=[True, False])
        self.assertRefusedWithoutWrites(self.run_script())

    def test_refusesWhenAttestationFails(self):
        self.scenario(attest_rc=1)
        self.assertRefusedWithoutWrites(self.run_script())
        self.assertEqual(self.calls("generate_appcast"), [])

    def test_attestationPinsRepoWorkflowAndTag(self):
        self.scenario()
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        (att,) = self.gh_calls("attestation", "verify")
        a = att["argv"]
        self.assertTrue(a[2].endswith("StackNest-v0.18.0.zip"))
        self.assertEqual(a[a.index("--repo") + 1], REPO)
        self.assertEqual(a[a.index("--signer-workflow") + 1], f"{REPO}/.github/workflows/release.yml")
        self.assertEqual(a[a.index("--source-ref") + 1], "refs/tags/v0.18.0")
        self.assertEqual(a[a.index("--source-digest") + 1], COMMIT)        # bound to the tag's commit
        (git,) = self.calls("git")
        self.assertEqual(os.path.realpath(git["argv"][1]), os.path.realpath(self.root))   # the repo, not the cwd

    def test_lightweightTagOnGitHubIsAccepted(self):
        self.scenario(remote_ref=["commit", COMMIT])
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.gh_calls("api", f"repos/{REPO}/git/tags/{TAG_OBJECT}"), [])

    def test_refusesWhenLocalTagMissing(self):
        self.scenario(local_commit=None)
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("git fetch --tags", r.stderr)
        self.assertEqual(self.gh_calls("release", "download"), [])
        self.assertEqual(self.gh_calls("attestation", "verify"), [])

    def test_refusesWhenTagCommitDiffersOnGitHub(self):
        for over in ({"remote_ref": ["commit", "f" * 40]},
                     {"tag_objects": {TAG_OBJECT: ["commit", "f" * 40]}},
                     {"remote_ref": None}):
            with self.subTest(over=over):
                self.setUp()
                self.scenario(**over)
                r = self.run_script()
                self.assertRefusedWithoutWrites(r)
                self.assertEqual(self.gh_calls("attestation", "verify"), [])
                self.assertEqual(self.gh_calls("release", "download"), [])
                # Force-fetching would make the moved tag look right: the advice must not suggest it.
                self.assertNotIn("--force", r.stderr)

    def test_refusesMalformedLocalCommit(self):
        self.scenario(local_commit="HEAD")
        self.assertRefusedWithoutWrites(self.run_script())
        self.assertEqual(self.gh_calls("attestation", "verify"), [])

    def test_refusesWhenShaMismatch(self):
        self.scenario()
        sha = self.state / "assets" / "StackNest-v0.18.0.zip.sha256"
        sha.write_text("0" * 64 + "  StackNest-v0.18.0.zip\n")
        self.assertRefusedWithoutWrites(self.run_script())

    def test_refusesWhenShaFileNamesAnotherFile(self):
        self.scenario()
        sha = self.state / "assets" / "StackNest-v0.18.0.zip.sha256"
        digest = sha.read_text().split()[0]
        sha.write_text(f"{digest}  StackNest-v0.17.1.zip\n")
        self.assertRefusedWithoutWrites(self.run_script())

    def test_refusesWhenSignerDiffers(self):
        self.scenario(check_rc=1)
        self.assertRefusedWithoutWrites(self.run_script())
        self.assertEqual(len(self.calls("check-release-app")), 1)
        self.assertEqual(self.calls("generate_appcast"), [])

    def test_refusesWhenVersionDiffers(self):
        self.scenario(short="0.18.1")
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("0.18.1", r.stderr)

    def test_rejectsNonIncreasingBuild(self):
        for build in ("18", "17"):
            with self.subTest(build=build):
                self.setUp()
                self.scenario(build=build, prev=((18, "0.17.1"), (17, "0.17.0")))
                r = self.run_script()
                self.assertRefusedWithoutWrites(r)
                self.assertEqual(self.calls("generate_appcast"), [])

    def test_non_increasing_build_says_to_bump_the_version(self):
        # A tag cannot be re-made (the release workflow refuses it), so the message must ask for a new tag.
        self.scenario(build="18", prev=((18, "0.17.1"),))
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("新しい版のタグ", r.stderr)
        self.assertNotIn("タグを作り直して", r.stderr)

    def test_build_number_with_leading_zero_is_decimal(self):
        # "010" is ten, not octal eight; "08" must not be a bash error ("value too great for base").
        for build, prev in (("010", 9), ("08", 7)):
            with self.subTest(build=build):
                self.setUp()
                self.scenario(build=build, prev=((prev, "0.17.1"),))
                r = self.run_script()
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertNotIn("value too great", r.stderr)
                self.assertEqual(len(self.calls("generate_appcast")), 1)

    def test_publish_accepts_a_sha256_without_trailing_newline(self):
        # printf '%s  %s' leaves no newline; read returns 1 at EOF but has read both values.
        self.scenario()
        sha = self.state / "assets" / "StackNest-v0.18.0.zip.sha256"
        sha.write_text(sha.read_text().rstrip("\n"))
        self.assertFalse(sha.read_text().endswith("\n"))
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("sha256 一致", r.stderr)

    def test_rejectsNonNumericBuild(self):
        self.scenario(build="19a")
        self.assertRefusedWithoutWrites(self.run_script())

    def test_refusesWhenFeedUnreachable(self):
        # A network failure must not be mistaken for "no appcast yet" (that would drop the history).
        self.scenario(feed_network_error=True)
        self.assertRefusedWithoutWrites(self.run_script())

    def test_refusesWhenFeedMissingButLatestReleaseHasAppcast(self):
        self.scenario(prev=None, latest_assets=["StackNest-v0.17.1.zip", "appcast.xml"])
        self.assertRefusedWithoutWrites(self.run_script())

    def test_refusesUnsignedAppcast(self):
        self.scenario(ga_unsigned=True)
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertEqual(len(self.calls("generate_appcast")), 1)

    def test_refusesAppcastWithWrongLength(self):
        self.scenario(ga_length_delta=1)
        self.assertRefusedWithoutWrites(self.run_script())

    # -- the first Sparkle release is the only one without a feed (A) ----------------------------

    def test_feedMissingRefusedAfterTheFirstSparkleRelease(self):
        for tag, build in (("v0.18.1", "20"), ("v0.19.0-rc.1", "20")):
            with self.subTest(tag=tag):
                self.setUp()
                self.scenario(tag=tag, build=build, prev=None)
                r = self.run_script(tag)
                self.assertRefusedWithoutWrites(r)
                self.assertIn("履歴", r.stderr)
                self.assertEqual(self.calls("generate_appcast"), [])

    def test_feedMissingRefusedWhenAnOlderReleaseHadAnAppcast(self):
        # Latest (v0.17.1) has no appcast, but an older published release does: the feed history exists.
        self.scenario(prev=None, other_releases=[
            {"id": 800, "tag_name": "v0.17.0", "draft": False, "assets": ["StackNest-v0.17.0.zip", "appcast.xml"]}])
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertEqual(self.calls("generate_appcast"), [])

    def test_feedMissingAllowedForAPrereleaseOfTheFirstSparkleRelease(self):
        self.scenario(tag="v0.18.0-rc.1", prev=None)
        r = self.run_script("v0.18.0-rc.1")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    # -- the feed's values cannot inject lines (B) ----------------------------------------------

    def test_rejectsNewlineInjectedFeedValue(self):
        # "&#10;" decodes to a newline; it must not add a max_version=0 line that lowers the check.
        self.scenario(build="18", prev=((18, "0.17.1"),))
        served = self.state / "served-appcast.xml"
        served.write_text(served.read_text().replace(
            "<sparkle:shortVersionString>0.17.1<", "<sparkle:shortVersionString>0.17.1&#10;max_version=0<"))
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertEqual(self.calls("generate_appcast"), [])

    # -- the draft and the published release are the ones that were checked (C) ----------------

    def test_refusesDraftWithExtraAssets(self):
        for extra in (["StackNest.dmg"], ["appcast.xml"]):
            with self.subTest(extra=extra):
                self.setUp()
                self.scenario(extra_draft_assets=extra)
                r = self.run_script()
                self.assertRefusedWithoutWrites(r)
                self.assertIn(extra[0], r.stderr)
                self.assertEqual(self.gh_calls("release", "download"), [])

    def test_prereleaseDraftWithAnAppcastIsRefused(self):
        self.scenario(tag="v0.19.0-rc.1", build="20", extra_draft_assets=["appcast.xml"])
        self.assertRefusedWithoutWrites(self.run_script("v0.19.0-rc.1"))

    def test_refusesWhenTheDraftIsReplacedBeforePublishing(self):
        self.scenario(draft_id_changes=True)
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertEqual(self.gh_calls("release", "edit"), [])
        self.assertIn("7777", r.stderr)

    def test_publishedReleaseIsReadBackAfterPublishing(self):
        for tag, build in (("v0.18.0", "19"), ("v0.19.0-rc.1", "20")):
            with self.subTest(tag=tag):
                self.setUp()
                self.scenario(tag=tag, build=build)
                r = self.run_script(tag)
                self.assertEqual(r.returncode, 0, r.stderr)
                gh = self.calls("gh")
                edit = next(i for i, c in enumerate(gh) if c["argv"][:2] == ["release", "edit"])
                reads = [i for i, c in enumerate(gh) if c["argv"][:2] == ["api", f"repos/{REPO}/releases/tags/{tag}"]]
                self.assertTrue(reads and reads[0] > edit, reads)

    def test_failsWhenThePublishedZipDigestDiffers(self):
        for tag, build in (("v0.18.0", "19"), ("v0.19.0-rc.1", "20")):
            with self.subTest(tag=tag):
                self.setUp()
                self.scenario(tag=tag, build=build, digest_override={f"StackNest-{tag}.zip": "sha256:" + "0" * 64})
                r = self.run_script(tag)
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertEqual(len(self.gh_calls("release", "edit")), 1)
                self.assertIn("公開済み", r.stderr)
                self.assertIn("digest", r.stderr)

    def test_failsClosedWhenTheApiGivesNoDigest(self):
        self.scenario(omit_digest=True)
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("公開済み", r.stderr)
        self.assertIn("digest", r.stderr)

    def test_refusesWhenAnAssetIsAddedToTheDraftAfterTheFirstRead(self):
        for tag, build in (("v0.18.0", "19"), ("v0.19.0-rc.1", "20")):
            with self.subTest(tag=tag):
                self.setUp()
                self.scenario(tag=tag, build=build, asset_added_on_draft_read=2)
                r = self.run_script(tag)
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertEqual(self.gh_calls("release", "edit"), [])
                self.assertIn("StackNest.dmg", r.stderr)
                if tag == "v0.18.0":     # appcast.xml is already attached: say how to clear it before a re-run
                    self.assertIn("下書きから appcast.xml を外して", r.stderr)

    def test_failsWhenThePublishedReleaseHasAnotherIdOrTag(self):
        for over, needle in (({"published_id_override": 4242}, "4242"),
                             ({"published_tag_override": "v9.9.9"}, "v9.9.9")):
            with self.subTest(over=over):
                self.setUp()
                self.scenario(**over)
                r = self.run_script()
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertEqual(len(self.gh_calls("release", "edit")), 1)
                self.assertIn("公開済み", r.stderr)
                self.assertIn(needle, r.stderr)

    def test_publishedReleaseReadIsRetried(self):
        self.scenario(tags_read_failures=2)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.gh_calls("api", f"repos/{REPO}/releases/tags/v0.18.0")), 3)

    def test_publishedReleaseThatCannotBeReadIsNotAMismatch(self):
        self.scenario(tags_read_failures=99)
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("公開済み", r.stderr)
        self.assertIn("読めません", r.stderr)
        self.assertNotIn("照合したもの", r.stderr)
        self.assertGreater(len(self.gh_calls("api", f"repos/{REPO}/releases/tags/v0.18.0")), 1)

    def test_refusesBeforePublishingWhenTheDraftZipDigestDiffers(self):
        for tag, build in (("v0.18.0", "19"), ("v0.19.0-rc.1", "20")):
            with self.subTest(tag=tag):
                self.setUp()
                self.scenario(tag=tag, build=build,
                              draft_digest_override={f"StackNest-{tag}.zip": "sha256:" + "0" * 64})
                r = self.run_script(tag)
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertEqual(self.gh_calls("release", "edit"), [])
                self.assertIn("digest", r.stderr)

    def test_draftWithoutDigestStillPublishes(self):
        # The draft's digest is checked only when GitHub reports one; the published release must have it.
        self.scenario(omit_draft_digest=True)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_prereleaseFailureDoesNotTalkAboutTheAppcast(self):
        tag = "v0.19.0-rc.1"
        self.scenario(tag=tag, build="20", digest_override={f"StackNest-{tag}.zip": "sha256:" + "0" * 64})
        r = self.run_script(tag)
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("公開済み", r.stderr)
        self.assertNotIn("appcast.xml", r.stderr)

    def test_failsWhenAnAssetAppearsAtPublishing(self):
        self.scenario(assets_added_at_publish=["StackNest.dmg"])
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("公開済み", r.stderr)
        self.assertIn("StackNest.dmg", r.stderr)

    # -- release notes: the heading is a fixed string (H) ---------------------------------------

    def test_releaseNotesIgnoreADecoyHeading(self):
        decoy = CHANGELOG.replace("## [0.18.0]", "## [0x18y0] - おとり\n\n- おとりの項目。\n\n## [0.18.0]", 1)
        self.scenario(changelog=decoy)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        uploaded = (self.state / "uploaded" / "appcast.xml").read_text()
        self.assertNotIn("おとり", uploaded)
        self.assertIn("アップデートの確認", uploaded)

    # -- release notes: the skipped versions (G88) -----------------------------------------------

    def notes(self):
        """The notes of the uploaded appcast's first item."""
        uploaded = (self.state / "uploaded" / "appcast.xml").read_text()
        return uploaded.split("<![CDATA[", 1)[1].split("]]>", 1)[0]

    def marks(self):
        """The build numbers marked in the notes: [Japanese, English]."""
        return [re.findall(r'<section data-sparkle-version="([^"]*)">', half) for half in self.notes().split("<hr>")]

    def test_notesHaveTheVersionsOfTheFeedNewestFirst(self):
        # Ordered by build number (as numbers: 9 is older than 10), whatever the order in the feed.
        self.scenario(tag="v0.18.4", build="23", prev=((9, "0.18.0"), (22, "0.18.3"), (10, "0.18.1")),
                      **changelogs(["0.18.4", "0.18.3", "0.18.2", "0.18.1", "0.18.0"]))
        r = self.run_script("v0.18.4")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.marks(), [["23", "22", "10", "9"]] * 2)
        ja, en = self.notes().split("<hr>")
        for half, item in ((ja, "項目"), (en, "Item")):
            self.assertEqual(re.findall(item + r" ([0-9]+\.[0-9]+\.[0-9]+)\.", half), ["0.18.4", "0.18.3", "0.18.1", "0.18.0"])
        self.assertNotIn("0.18.2", self.notes())             # in the changelog but never in the feed

    def test_notesStopAtTenVersions(self):
        # Ten with this version. The eleventh is left out, so its missing section does not matter.
        prev = tuple((b, f"0.18.{b}") for b in range(20, 9, -1))
        self.scenario(tag="v0.18.21", build="21", prev=prev, **changelogs([f"0.18.{b}" for b in range(21, 11, -1)]))
        r = self.run_script("v0.18.21")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.marks(), [[str(b) for b in range(21, 11, -1)]] * 2)

    def test_refusesWhenAListedVersionHasNoSection(self):
        both = changelogs(["0.18.4", "0.18.3", "0.18.2"])
        for key, name in (("changelog", "CHANGELOG.md"), ("changelog_en", "CHANGELOG.en.md")):
            with self.subTest(key=key):
                self.setUp()
                self.scenario(tag="v0.18.4", build="23", prev=((22, "0.18.3"), (21, "0.18.2")),
                              **{**both, key: changelogs(["0.18.4", "0.18.3"])[key]})
                r = self.run_script("v0.18.4")
                self.assertRefusedWithoutWrites(r)
                self.assertIn(f"{name} に 0.18.2 の節がありません", r.stderr)
                # What to do next: the heading's form, in both files, and a new tag (the tag's commit is read).
                self.assertIn("## [0.18.2]", r.stderr)
                self.assertIn("日英の両方", r.stderr)
                self.assertIn("新しい版のタグ", r.stderr)
                self.assertEqual(self.calls("generate_appcast"), [])

    def test_refusesAFeedWithRepeatedOrOddVersions(self):
        for label, prev in (("same version", ((22, "0.18.3"), (21, "0.18.3"))),
                            ("same build", ((22, "0.18.3"), (22, "0.18.2"))),
                            ("same build, leading zero", ((22, "0.18.3"), ("022", "0.18.2"))),
                            ("this version", ((22, "0.18.4"), (21, "0.18.3"))),
                            ("prerelease", ((22, "0.18.3"), (21, "0.18.2-rc.1"))),
                            ("two numbers", ((22, "0.18.3"), (21, "0.18"))),
                            ("no version", ((22, "0.18.3"), (21, "")))):
            with self.subTest(label=label):
                self.setUp()
                self.scenario(tag="v0.18.4", build="23", prev=prev,
                              **changelogs(["0.18.4", "0.18.3", "0.18.2", "0.18.2-rc.1", "0.18"]))
                r = self.run_script("v0.18.4")
                self.assertRefusedWithoutWrites(r)
                self.assertIn("公開中の appcast の版を説明に使えません", r.stderr)
                self.assertEqual(self.calls("generate_appcast"), [])

    def test_refusesWhenASectionIsCutShort(self):
        # awk writes a part of the section and fails: what it wrote must not be published.
        self.scenario()
        awk = self.bin / "awk"
        awk.write_text('#!/bin/bash\nif [[ "$1" != -v ]]; then exec /usr/bin/awk "$@"; fi\n'
                       'echo "### cut short"\nexit 2\n')
        awk.chmod(0o755)
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("CHANGELOG.md", r.stderr)
        self.assertEqual(self.calls("generate_appcast"), [])

    def test_refusesWhenTheNotesScriptFails(self):
        self.scenario()
        (self.script.parent / "release-notes.py").write_text('import sys\nprint("<div>cut short")\nsys.exit(1)\n')
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("リリースノートの HTML を作れませんでした", r.stderr)
        self.assertEqual(self.calls("generate_appcast"), [])

    def test_firstReleaseNotesHaveOneSection(self):
        self.scenario(prev=None)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.marks(), [["19"], ["19"]])

    def test_feedSignatureIsCheckedBeforeTheChangelogIsRead(self):
        for over in ({"verify_fail": "prev"}, {"keychain_pubkey": "ANOTHERKEY000000000000000000000000000000000="}):
            with self.subTest(over=over):
                self.setUp()
                self.scenario(**over)
                self.assertRefusedWithoutWrites(self.run_script())
                self.assertEqual([c for c in self.gh_calls("api") if "/contents/" in " ".join(c["argv"])], [])

    def test_prereleaseMakesNoNotes(self):
        self.scenario(tag="v0.19.0-rc.1", build="20")
        r = self.run_script("v0.19.0-rc.1")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual([c for c in self.gh_calls("api") if "/contents/" in " ".join(c["argv"])], [])
        self.assertEqual(list(self.tmpdir.rglob("*.html")), [])

    def test_refusesWhenTheNotesInTheAppcastDiffer(self):
        ja_en = '<section data-sparkle-version="18">'
        for label, change in (("Japanese mark", [[ja_en, '<section data-sparkle-version="17">']]),
                              ("English mark only", [["<hr>", '<hr><section data-sparkle-version="1"></section>']]),
                              ("no language split", [["<hr>", ""]])):
            with self.subTest(label=label):
                self.setUp()
                self.scenario(ga_notes_replace=change)
                r = self.run_script()
                self.assertRefusedWithoutWrites(r)
                self.assertIn("説明の版の並び", r.stderr)
                self.assertEqual(len(self.calls("generate_appcast")), 1)

    # -- success paths ------------------------------------------------------------------------

    def test_stablePublishesWithAppcast(self):
        self.scenario()
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        gh = self.calls("gh")
        idx = {i: c for i, c in enumerate(gh)}
        upload = [i for i, c in idx.items() if c["argv"][:2] == ["release", "upload"]]
        edit = [i for i, c in idx.items() if c["argv"][:2] == ["release", "edit"]]
        self.assertEqual(len(upload), 1)
        self.assertEqual(len(edit), 1)
        self.assertLess(upload[0], edit[0])
        up = gh[upload[0]]["argv"]
        self.assertEqual(up[2], "v0.18.0")
        self.assertIn("appcast.xml", up)
        self.assertEqual(up[up.index("--repo") + 1], REPO)
        self.assertFalse(any(a.startswith("/") for a in up), up)    # relative paths only (identifier guard)
        ed = gh[edit[0]]["argv"]
        self.assertEqual(ed[2], "v0.18.0")
        self.assertIn("--draft=false", ed)
        self.assertIn("--latest", ed)
        self.assertNotIn("--prerelease", ed)
        self.assertEqual(ed[ed.index("--repo") + 1], REPO)
        # The feed is fetched again after publishing and matches what was uploaded.
        all_calls = self.calls()
        edit_pos = next(i for i, c in enumerate(all_calls) if c["cmd"] == "gh" and c["argv"][:2] == ["release", "edit"])
        self.assertTrue(any(c["cmd"] == "curl" and c["argv"][-1] == FEED for c in all_calls[edit_pos:]))
        self.assertEqual((self.state / "served-appcast.xml").read_text(),
                         (self.state / "uploaded" / "appcast.xml").read_text())
        # Work happened outside the repo (under TMPDIR).
        tmpdir = os.path.realpath(self.tmpdir)
        self.assertTrue(os.path.realpath(gh[upload[0]]["cwd"]).startswith(tmpdir), gh[upload[0]]["cwd"])
        ga = self.calls("generate_appcast")[0]["argv"]
        self.assertTrue(os.path.realpath(ga[-1]).startswith(tmpdir), ga[-1])
        self.assertFalse(list(self.root.rglob("*.zip")))

    def test_usesMaximumVersionsZero(self):
        self.scenario()
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        (ga,) = self.calls("generate_appcast")
        a = ga["argv"]
        self.assertEqual(a[a.index("--maximum-versions") + 1], "0")
        self.assertEqual(a[a.index("--account") + 1], "stacknest")
        self.assertNotIn("--ed-key-file", a)
        self.assertEqual(a[a.index("--download-url-prefix") + 1],
                         f"https://github.com/{REPO}/releases/download/v0.18.0/")
        self.assertEqual(a[a.index("--full-release-notes-url") + 1],
                         f"https://github.com/{REPO}/releases/tag/v0.18.0")
        self.assertIn("--embed-release-notes", a)
        rec = json.loads((self.state / "generate_appcast.json").read_text())
        self.assertEqual(rec["input"], appcast(((18, "0.17.1"),)))      # previous feed passed as history
        self.assertEqual(rec["files"], ["StackNest-v0.18.0.html", "StackNest-v0.18.0.zip", "appcast.xml"])
        uploaded = (self.state / "uploaded" / "appcast.xml").read_text()
        self.assertIn("<sparkle:version>18</sparkle:version>", uploaded)     # history kept
        self.assertIn("<sparkle:version>19</sparkle:version>", uploaded)

    def test_keychainDialogNoticeBeforeGenerateAppcast(self):
        self.scenario()
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        err = r.stderr
        self.assertIn("Always Allow", err)
        self.assertIn("「許可」", err)
        self.assertLess(err.index("「許可」"), err.index("FAKE-GENERATE-KEYS-RAN"))
        self.assertLess(err.index("「許可」"), err.index("FAKE-GENERATE-APPCAST-RAN"))

    def test_releaseNotesAreStaticHtmlFromChangelog(self):
        self.scenario()
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        uploaded = (self.state / "uploaded" / "appcast.xml").read_text()
        notes = uploaded.split("<![CDATA[", 1)[1].split("]]>", 1)[0]
        self.assertIn("アップデートの確認", notes)
        self.assertIn("<strong>アップデートの確認</strong>", notes)
        self.assertIn("<code>設定 ▸ 一般</code>", notes)
        self.assertIn('<a href="https://github.com/shelfsmith/stacknest">GitHub</a>', notes)
        self.assertIn("&lt;b&gt;タグ&lt;/b&gt;", notes)
        self.assertIn("&amp;", notes)
        self.assertNotIn("<script", notes.lower())
        hrefs = [seg.split('"')[0] for seg in notes.split('href="')[1:]]
        self.assertTrue(hrefs)
        for h in hrefs:
            self.assertTrue(h.startswith("https://"), h)               # no javascript: or other schemes
        self.assertIn("前の版の項目", notes)                       # the versions of the published feed too
        self.assertNotIn("試しの版です", notes)
        self.assertNotIn("[0.18.0]: https", notes)                # link definitions dropped
        self.assertIn("CHANGELOG.en.md", notes)
        self.assertIn("JavaScript: 本文の中の語", notes)               # plain prose does not block the release
        self.assertNotIn("<body", notes.lower())
        self.assertNotIn("<!doctype", notes.lower())

    def test_refusesWhenKeychainKeyDiffers(self):
        self.scenario(keychain_pubkey="ANOTHERKEY000000000000000000000000000000000=")
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("sparkle-public-key.txt", r.stderr)
        self.assertEqual(self.calls("generate_appcast"), [])
        (gk,) = self.calls("generate_keys")
        self.assertEqual(gk["argv"], ["--account", "stacknest", "-p"])

    def test_refusesWhenPreviousFeedSignatureInvalid(self):
        self.scenario(verify_fail="prev")
        self.assertRefusedWithoutWrites(self.run_script())
        self.assertEqual(self.calls("generate_appcast"), [])

    def test_refusesWhenNewAppcastSignatureInvalid(self):
        self.scenario(verify_fail="new")
        self.assertRefusedWithoutWrites(self.run_script())
        self.assertEqual(len(self.calls("generate_appcast")), 1)

    def test_verifiesKeyAndBothFeeds(self):
        self.scenario()
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        names = [c["cmd"] for c in self.calls() if c["cmd"] in ("generate_keys", "sign_update", "generate_appcast")]
        self.assertEqual(names, ["generate_keys", "sign_update", "generate_appcast", "sign_update"])
        prev_v, new_v = self.calls("sign_update")
        self.assertEqual(Path(prev_v["argv"][-1]).name, "prev-appcast.xml")
        self.assertEqual(Path(new_v["argv"][-1]).parent.name, "archives")
        self.assertEqual(Path(new_v["argv"][-1]).name, "appcast.xml")
        for c in (prev_v, new_v):
            self.assertEqual(c["argv"][:3], ["--account", "stacknest", "--verify"])
            self.assertNotIn("--ed-key-file", c["argv"])

    def test_firstReleaseVerifiesOnlyNewAppcast(self):
        self.scenario(prev=None)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        (v,) = self.calls("sign_update")
        self.assertEqual(Path(v["argv"][-1]).name, "appcast.xml")

    def test_releaseNotesHaveJapaneseThenEnglish(self):
        self.scenario()
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        uploaded = (self.state / "uploaded" / "appcast.xml").read_text()
        notes = uploaded.split("<![CDATA[", 1)[1].split("]]>", 1)[0]
        self.assertIn("<strong>Update checks</strong>", notes)
        self.assertIn("<code>Settings ▸ General</code>", notes)
        self.assertIn("&lt;i&gt;escaped&lt;/i&gt;", notes)
        self.assertIn("Previous English item", notes)
        self.assertLess(notes.index("アップデートの確認"), notes.index("Update checks"))
        self.assertIn("releases/tag/v0.18.0", notes)

    def test_refusesWhenEnglishChangelogSectionMissing(self):
        self.scenario(changelog_en="# Changelog\n\n## [0.17.1] - x\n\n- a\n")
        r = self.run_script()
        self.assertRefusedWithoutWrites(r)
        self.assertIn("CHANGELOG.en.md", r.stderr)

    def test_refusesWhenChangelogSectionMissing(self):
        self.scenario(changelog="# Changelog\n\n## [0.17.1] - x\n\n- a\n")
        self.assertRefusedWithoutWrites(self.run_script())

    def test_firstSparkleReleaseAllowedWithoutFeed(self):
        self.scenario(prev=None)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("appcast", (r.stdout + r.stderr).lower())
        rec = json.loads((self.state / "generate_appcast.json").read_text())
        self.assertIsNone(rec["input"])
        self.assertEqual(len(self.gh_calls("release", "upload")), 1)

    def test_prereleaseSkipsAppcast(self):
        self.scenario(tag="v0.19.0-rc.1", build="20")
        r = self.run_script("v0.19.0-rc.1")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.calls("generate_appcast"), [])
        self.assertEqual(self.calls("fetch-sparkle-tools"), [])
        self.assertEqual(self.calls("generate_keys"), [])
        self.assertEqual(self.calls("sign_update"), [])
        self.assertEqual(self.gh_calls("release", "upload"), [])
        (ed,) = self.gh_calls("release", "edit")
        a = ed["argv"]
        self.assertEqual(a[2], "v0.19.0-rc.1")
        self.assertIn("--draft=false", a)
        self.assertIn("--prerelease", a)
        self.assertNotIn("--latest", a)
        self.assertIn("--latest=false", a)
        self.assertEqual(len(self.calls("check-release-app")), 1)
        self.assertEqual(len(self.gh_calls("attestation", "verify")), 1)

    def test_prereleaseStillRejectsNonIncreasingBuild(self):
        self.scenario(tag="v0.19.0-rc.1", build="18")
        self.assertRefusedWithoutWrites(self.run_script("v0.19.0-rc.1"))

    def test_writesUseGhGuarded(self):
        for tag, build in (("v0.18.0", "19"), ("v0.19.0-rc.1", "20")):
            with self.subTest(tag=tag):
                self.setUp()
                self.scenario(tag=tag, build=build)
                r = self.run_script(tag)
                self.assertEqual(r.returncode, 0, r.stderr)
                writes = self.writes()
                self.assertTrue(writes)
                for w in writes:
                    self.assertTrue(w["guarded"], w)
        text = SCRIPT.read_text()
        for line in text.splitlines():
            s = line.strip()
            if s.startswith("#") or s.startswith("echo "):     # comments and printed advice
                continue
            for verb in ("release upload", "release edit", "release create", "release delete"):
                if verb in s:
                    self.assertIn("$GUARD", s, s)

    def test_failsLoudlyWhenPublishedFeedDiffers(self):
        self.scenario(corrupt_after_publish=True)
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertEqual(len(self.gh_calls("release", "edit")), 1)     # it was published
        self.assertIn("公開済み", r.stderr)
        self.assertGreater(len(self.calls("sleep")), 0)                 # it retried before giving up
        # The recovery commands name the guard by its absolute path (they are run after a cd).
        guard = f"{self.root}/Scripts/gh-guarded.sh"
        self.assertIn(f"{guard} release edit <前のタグ> --repo {REPO} --latest", r.stderr)
        # Immutable releases (enabled after 0.18.0): a published release cannot be turned back into a draft
        # or have its assets replaced, so the advice is to move Latest back and publish a new version.
        self.assertNotIn("--clobber", r.stderr)
        self.assertNotIn("下書きに戻す", r.stderr)
        self.assertIn("版を上げて出し直す", r.stderr)

    def test_waitsMinutesForTheLatestRedirectToMove(self):
        # 2026-12-06 (0.18.0): GitHub served releases/latest/download from the previous release for a few
        # minutes after publishing; five reads 5 s apart gave up although the release was fine.
        self.scenario(stale_feed_reads=12)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        waited = sum(int(c["argv"][0]) for c in self.calls("sleep"))
        self.assertGreaterEqual(waited, 300)

    def test_feedWaitIsBounded(self):
        self.scenario(stale_feed_reads=1000)
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("公開済み", r.stderr)
        waited = sum(int(c["argv"][0]) for c in self.calls("sleep"))
        self.assertLessEqual(waited, 1200)

    def test_testDrOverrideNeverReachesTheCheck(self):
        # The fake check-release-app.sh asserts STACKNEST_TEST_DR_FILE is not in its environment.
        self.scenario()
        r = self.run_script(STACKNEST_TEST_DR_FILE=str(self.tmp / "dr.txt"))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.calls("check-release-app")), 1)


MONOTONIC = SCRIPT.parent / "check-build-monotonic.sh"


class CheckBuildMonotonicTests(unittest.TestCase):
    """Scripts/release/check-build-monotonic.sh（release.yml がビルドの前に使う）。偽の curl と偽の appcast で動かす。

    publish-release.sh の appcast_info と同じ規則で、公開中の最大の sparkle:version より大きいときだけ 0。
    0.18.0 は公開済みなので、404 は常に 1（publish-release.sh は 0.18.0 だけ 404 を許すが、もう要らない）。
    """

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="check-build-monotonic-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.state = self.tmp / "state"
        self.state.mkdir()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text(f"#!{PY}\n" + FAKE_CURL)
        curl.chmod(0o755)
        (self.state / "scenario.json").write_text(json.dumps({"feed": FEED}))

    def serve(self, text):
        served = self.state / "served-appcast.xml"
        if text is None:
            if served.exists():
                served.unlink()
        else:
            served.write_text(text)

    def run_check(self, build, feed=FEED, **scenario):
        if scenario:
            (self.state / "scenario.json").write_text(json.dumps({"feed": FEED, **scenario}))
        env = {"PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", "FAKE_STATE": str(self.state),
               "TMPDIR": str(self.tmp), "LANG": "en_US.UTF-8"}
        return subprocess.run(["/bin/bash", str(MONOTONIC), build, feed], capture_output=True, text=True,
                              env=env, cwd=str(self.tmp))

    def test_script_exists_and_is_executable(self):
        self.assertTrue(MONOTONIC.exists(), MONOTONIC)
        self.assertTrue(os.access(MONOTONIC, os.X_OK))

    def test_build_must_be_above_the_published_maximum(self):
        self.serve(appcast(((21, "0.18.2"), (20, "0.18.1"))))
        for build, want in (("22", 0), ("21", 1), ("20", 1), ("010", 1), ("022", 0)):
            with self.subTest(build=build):
                r = self.run_check(build)
                self.assertEqual(r.returncode, want, r.stdout + r.stderr)

    def test_leading_zero_is_decimal(self):
        # "010" is ten (not octal eight); "08" must not be a bash error.
        for build, prev, want in (("010", 9, 0), ("010", 10, 1), ("08", 7, 0)):
            with self.subTest(build=build, prev=prev):
                self.serve(appcast(((prev, "0.17.1"),)))
                r = self.run_check(build)
                self.assertEqual(r.returncode, want, r.stdout + r.stderr)
                self.assertNotIn("value too great", r.stderr)

    def test_maximum_is_over_all_items_not_the_top(self):
        self.serve(appcast(((20, "0.18.1"), (21, "0.18.2"))))
        self.assertEqual(self.run_check("21").returncode, 1)
        self.assertEqual(self.run_check("22").returncode, 0)

    def test_missing_feed_is_refused(self):
        self.serve(None)
        r = self.run_check("22")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("404", r.stderr)

    def test_unreachable_feed_is_refused(self):
        self.serve(appcast(((21, "0.18.2"),)))
        self.assertEqual(self.run_check("22", feed_network_error=True).returncode, 1)

    def test_broken_or_odd_feeds_are_refused(self):
        good = appcast(((21, "0.18.2"),))
        for label, text in (
                ("not xml", "<rss><channel><item>"),
                ("non-numeric version", good.replace("<sparkle:version>21<", "<sparkle:version>21a<")),
                ("doctype", good.replace("<?xml version=\"1.0\" standalone=\"yes\"?>\n",
                                         "<?xml version=\"1.0\"?>\n<!DOCTYPE rss [<!ENTITY x \"1\">]>\n"))):
            with self.subTest(label=label):
                self.serve(text)
                self.assertEqual(self.run_check("22").returncode, 1)

    def test_bad_build_argument_is_refused(self):
        self.serve(appcast(((21, "0.18.2"),)))
        for build in ("", "22a", "-1", "2 2"):
            with self.subTest(build=build):
                self.assertNotEqual(self.run_check(build).returncode, 0)

    def test_agrees_with_publish_release(self):
        # The same appcast and build number: publish-release.sh passes its build check exactly when this does.
        good = appcast(((21, "0.18.2"), (20, "0.18.1")))
        cases = [(good, "22"), (good, "21"), (good, "20"), (appcast(((9, "0.17.1"),)), "010"),
                 (appcast(((10, "0.17.1"),)), "010"), ("<rss><channel><item>", "22"),
                 (good.replace("<sparkle:version>21<", "<sparkle:version>x<"), "22")]
        for feed, build in cases:
            with self.subTest(build=build, feed=feed[:60]):
                self.serve(feed)
                mine = self.run_check(build).returncode == 0
                pub = PublishReleaseTests("test_script_exists_and_is_executable")
                pub.setUp()
                self.addCleanup(shutil.rmtree, pub.tmp, True)
                pub.scenario(build=build, prev=((1, "0.0.1"),))
                (pub.state / "served-appcast.xml").write_text(feed)
                r = pub.run_script()
                theirs = f"CFBundleVersion {build} > 公開中の" in r.stderr
                self.assertEqual(mine, theirs, r.stderr[-800:])


if __name__ == "__main__":
    unittest.main()
