#!/bin/bash
#
# make-update-smoke-builds.sh
#
# 自動アップデート（Sparkle）の通しの smoke 用に、Release 構成の StackNest を 2 つ（旧 9998・新 9999）作り、
# 試験用の鍵で署名した appcast と、拒まれるべき 2 つの見本（署名の違う zip・署名の無い appcast）を出す。
# 本番の鍵（キーチェーンの stacknest）と本番のフィードは使わない。作ったものは配らない・リポジトリに入れない。
#
#   Scripts/release/make-update-smoke-builds.sh [--validate-only] <out-dir> <feed-base-url>
#
#   <out-dir>        出力先（リポジトリの外。無いか空のディレクトリ）。中身をそのまま <feed-base-url> で配る
#   <feed-base-url>  試験用のフィードの置き場（https://<host>/<path>/ の形。末尾の / は補う）
#   --validate-only  引数の確かめだけをして終わる（試験用）
#
# 出すもの（<out-dir> は配る。鍵とビルドの作業場は配らない兄弟のディレクトリに置く）:
#   <out-dir>/appcast.xml, StackNest-9999.zip      … 正しい更新（試験の鍵で zip とフィードを署名）
#   <out-dir>/negative-wrong-key/                  … フィードは試験の鍵で署名、zip の edSignature だけ別の鍵
#   <out-dir>/negative-unsigned-appcast/           … zip の署名は正しく、フィードの署名だけが無い
#   <out-dir>/install/StackNest-9998.zip           … M4 に入れる旧版
#   <out-dir>/README.txt                           … フィードの URL・ファイルの一覧・配り方
#   <out-dir>-keys/  試験の鍵（32 バイトの種・base64・0600）と公開鍵。<out-dir> の外（配らない）
#   <out-dir>-work/  署名した app・生成の作業場・ログ
#
# 手順: 引数の確かめ → Sparkle の道具（fetch-sparkle-tools.sh）→ 鍵 2 つ（CryptoKit。キーチェーンは使わない）
#   → Universal の Release ビルドと helper → 2 つの app の Info.plist の版・SUFeedURL・SUPublicEDKey を差し替え
#   → sign-app.sh（本物の identity）→ check-release-app.sh --allow-test-feed が 0、フラグなしでは
#   SUFeedURL と SUPublicEDKey の 2 件だけで 1 → zip → generate_appcast --ed-key-file → 見本 2 つ
#   → sign_update --verify で 5 つの期待（正しい 2 つが通り、拒まれるべき 2 つが落ちる、など）を確かめる。
# 更新の画面の説明は、作業ツリーの CHANGELOG の新しい安定版 3 つの節に 9999・9998・9997 を当てて release-notes.py で作る。
# 9998 を入れた Mac の更新の画面には、いちばん新しい版の節だけが出る（9998 とそれより古い節は隠れる）。
# 鍵の中身は表示しない。Package.resolved はビルドの後に元へ戻す。

set -euo pipefail

log() { echo "make-update-smoke-builds: $*" >&2; }
die() { log "error: $*"; exit 1; }
usage() { echo "usage: make-update-smoke-builds.sh [--validate-only] <out-dir> <feed-base-url>" >&2; exit 2; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd -P)"

VALIDATE_ONLY=0
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --validate-only) VALIDATE_ONLY=1 ;;
        -*) usage ;;
        *) ARGS+=("$arg") ;;
    esac
done
[[ ${#ARGS[@]} -eq 2 ]] || usage
OUT_ARG="${ARGS[0]}"
FEED_ARG="${ARGS[1]}"

# --- Feed base URL: same rule as AppUpdater (https, a host, no user info), plus no query/fragment.
[[ "$FEED_ARG" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/%-]*)?$ ]] \
    || die "feed base URL must be https://<host>[:port]/<path>/ without user info, query or fragment: $FEED_ARG"
FEED_BASE="${FEED_ARG%/}/"
FEED_URL="${FEED_BASE}appcast.xml"

# --- Output directory: outside the repository, absent or empty; its sibling key/work dirs likewise.
OUT_PARENT="$(dirname "$OUT_ARG")"
[[ -d "$OUT_PARENT" ]] || die "parent of out-dir does not exist: $OUT_PARENT"
OUT="$(cd "$OUT_PARENT" && pwd -P)/$(basename "$OUT_ARG")"
[[ "$(basename "$OUT")" != "." && "$(basename "$OUT")" != ".." && "$(basename "$OUT")" != "/" ]] \
    || die "out-dir must name a directory: $OUT_ARG"
case "$OUT/" in
    "$REPO"/*) die "out-dir must be outside the repository ($REPO): $OUT" ;;
esac
case "$REPO/" in
    "$OUT"/*) die "out-dir must not contain the repository ($REPO): $OUT" ;;
esac
KEYS="${OUT}-keys"
WORK="${OUT}-work"
for d in "$OUT" "$KEYS" "$WORK"; do
    if [[ -L "$d" ]]; then
        die "refusing a symlink: $d"
    elif [[ -e "$d" ]]; then
        [[ -d "$d" ]] || die "not a directory: $d"
        [[ -z "$(ls -A "$d")" ]] || die "directory is not empty (this script never deletes anything; use a new out-dir): $d"
    fi
done

if [[ $VALIDATE_ONLY -eq 1 ]]; then
    echo "make-update-smoke-builds: arguments OK (out-dir $OUT, feed $FEED_URL)"
    exit 0
fi

umask 077
mkdir -p "$OUT" "$KEYS" "$WORK/logs" "$WORK/apps" "$WORK/gen"
chmod 755 "$OUT"

# --- 0. Release notes, before the long build: the newest three stable versions of the changelogs in the working
# tree, marked with the builds 9999, 9998 and 9997 (the smoke versions have no section of their own).
# Same extraction as publish-release.sh.
changelog_section() {
    awk -v v="$2" '
      index($0, "## [" v "]") == 1 { sub(/^## /, "### "); print; inside = 1; next }
      inside && /^## / { exit }
      inside && /^\[[^]]+\]: / { next }
      inside { print }
    ' "$1" > "$3" && [[ -s "$3" ]]     # "&&": set -e is off when the caller uses "||"
}
NOTES_HTML="$WORK/release-notes.html"
NOTE_VERSIONS="$(sed -nE 's/^## \[([0-9]+\.[0-9]+\.[0-9]+)\].*/\1/p' "$REPO/CHANGELOG.md" | sed -n '1,3p')"
[[ "$(wc -l <<<"$NOTE_VERSIONS" | tr -d ' ')" == 3 ]] || die "CHANGELOG.md has fewer than three stable versions"
NOTE_ARGS=("v${NOTE_VERSIONS%%$'\n'*}")
note_build=9999
while read -r note_version; do
    NOTE_ARGS+=("$note_build")
    for cl in CHANGELOG.md CHANGELOG.en.md; do
        changelog_section "$REPO/$cl" "$note_version" "$WORK/section-$note_build-$cl" \
            || die "$cl has no section for $note_version"
        NOTE_ARGS+=("$WORK/section-$note_build-$cl")
    done
    note_build=$((note_build - 1))
done <<<"$NOTE_VERSIONS"
python3 -I "$SCRIPT_DIR/release-notes.py" "${NOTE_ARGS[@]}" >"$NOTES_HTML" || die "release-notes.py failed"

# --- 1. Sparkle tools.
SPARKLE_BIN="$("$SCRIPT_DIR/fetch-sparkle-tools.sh")"
GENERATE_APPCAST="$SPARKLE_BIN/generate_appcast"
SIGN_UPDATE="$SPARKLE_BIN/sign_update"

# --- 2. Two throwaway Ed25519 keys (32-byte seed, base64, mode 0600). Only the public key is printed.
TEST_KEY="$KEYS/test-ed25519.key"
OTHER_KEY="$KEYS/other-ed25519.key"
KEYGEN="$WORK/keygen.swift"
cat >"$KEYGEN" <<'SWIFT'
import CryptoKit
import Foundation
// Writes a new Ed25519 private key (the 32-byte seed, base64) to argv[1] with mode 0600 and prints
// only the public key (base64). The seed is never printed.
let path = CommandLine.arguments[1]
let key = Curve25519.Signing.PrivateKey()
let seed = Data(key.rawRepresentation.base64EncodedString().utf8)
guard FileManager.default.createFile(atPath: path, contents: seed, attributes: [.posixPermissions: 0o600]) else {
    FileHandle.standardError.write(Data("cannot write \(path)\n".utf8))
    exit(1)
}
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
TEST_PUB="$(xcrun swift "$KEYGEN" "$TEST_KEY")" || die "test key generation failed"
xcrun swift "$KEYGEN" "$OTHER_KEY" >/dev/null || die "other key generation failed"
[[ "$TEST_PUB" =~ ^[A-Za-z0-9+/]{43}=$ ]] || die "unexpected public key format"
echo "$TEST_PUB" >"$KEYS/test-public-key.txt"
log "test keys written to $KEYS (public key in test-public-key.txt)"

# --- 3. Universal Release build of the app and the helper (Package.resolved restored afterwards).
RESOLVED="$REPO/Package.resolved"
cp -p "$RESOLVED" "$WORK/Package.resolved.before"
restore_resolved() {
    if ! cmp -s "$WORK/Package.resolved.before" "$RESOLVED"; then
        cp -p "$WORK/Package.resolved.before" "$RESOLVED"
        log "restored $RESOLVED"
    fi
}
trap restore_resolved EXIT

log "building the app (Release, Universal); log: $WORK/logs/xcodebuild.log"
(cd "$REPO/App" && xcodegen generate) >"$WORK/logs/xcodegen.log" 2>&1 || die "xcodegen failed (see $WORK/logs/xcodegen.log)"
# Pin the app's packages to App/Package.resolved (otherwise Xcode reads and rewrites the root file).
"$REPO/Scripts/install-app-package-resolved.sh" >>"$WORK/logs/xcodegen.log" 2>&1 \
    || die "install-app-package-resolved.sh failed (see $WORK/logs/xcodegen.log)"
# Coverage off: the auto-generated scheme instruments Release too, and check-release-app.sh rejects that (G70).
(cd "$REPO/App" && xcodebuild -scheme StackNest -configuration Release -derivedDataPath build \
    -onlyUsePackageVersionsFromResolvedFile CLANG_COVERAGE_MAPPING=NO \
    ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build) >"$WORK/logs/xcodebuild.log" 2>&1 \
    || die "xcodebuild failed (see $WORK/logs/xcodebuild.log)"
log "building the helper (universal); log: $WORK/logs/swift-build.log"
(cd "$REPO" && swift build -c release --only-use-versions-from-resolved-file --arch x86_64 --arch arm64 --product stacknest-cli) \
    >"$WORK/logs/swift-build.log" 2>&1 || die "swift build failed (see $WORK/logs/swift-build.log)"
restore_resolved
BUILT_APP="$REPO/App/build/Build/Products/Release/StackNest.app"
BUILT_HELPER="$REPO/.build/apple/Products/Release/stacknest-cli"
[[ -d "$BUILT_APP" ]] || die "built app not found: $BUILT_APP"
[[ -f "$BUILT_HELPER" ]] || die "built helper not found: $BUILT_HELPER"

# --- 4. Two test apps: version, test feed, test key; signed with the real identity and checked.
make_app() {
    local build="$1" short="$2" dir="$WORK/apps/$1" app info out rc ng
    mkdir -p "$dir"
    app="$dir/StackNest.app"
    ditto "$BUILT_APP" "$app"
    mkdir -p "$app/Contents/Helpers"
    cp "$BUILT_HELPER" "$app/Contents/Helpers/stacknest-cli"
    info="$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$info"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $short" "$info"
    /usr/libexec/PlistBuddy -c "Set :SUFeedURL $FEED_URL" "$info"
    /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $TEST_PUB" "$info"

    "$SCRIPT_DIR/sign-app.sh" "$app" >"$WORK/logs/sign-$build.log" 2>&1 \
        || die "sign-app.sh failed for $build (see $WORK/logs/sign-$build.log)"

    "$SCRIPT_DIR/check-release-app.sh" "$app" --allow-test-feed >"$WORK/logs/check-$build-allow-test-feed.log" 2>&1 \
        || die "check-release-app.sh --allow-test-feed failed for $build (see $WORK/logs/check-$build-allow-test-feed.log)"

    # Without the flag the check must stop it, and only because of the two test values.
    set +e
    out="$("$SCRIPT_DIR/check-release-app.sh" "$app" 2>&1)"
    rc=$?
    set -e
    printf '%s\n' "$out" >"$WORK/logs/check-$build-no-flag.log"
    [[ $rc -eq 1 ]] || die "check-release-app.sh without --allow-test-feed exited $rc for $build (expected 1)"
    ng="$(grep -c '^check-release-app: NG: ' <<<"$out" || true)"
    [[ "$ng" -eq 2 ]] \
        && grep -q '^check-release-app: NG: Info.plist SUFeedURL is ' <<<"$out" \
        && grep -q '^check-release-app: NG: Info.plist SUPublicEDKey is ' <<<"$out" \
        || die "check-release-app.sh without the flag should fail only on SUFeedURL and SUPublicEDKey for $build (see $WORK/logs/check-$build-no-flag.log)"
    log "$build ($short): check --allow-test-feed 0, without the flag 1 (SUFeedURL, SUPublicEDKey only)"
}
make_app 9998 0.18.0-smoke.1
make_app 9999 0.18.0-smoke.2

# The archive holds StackNest.app (same bundle name as the installed app).
mkdir -p "$OUT/install"
chmod 755 "$OUT/install"
(cd "$WORK/apps/9998" && ditto -c -k --keepParent StackNest.app "$OUT/install/StackNest-9998.zip")
ZIP_DIR="$WORK/gen/good"
mkdir -p "$ZIP_DIR"
(cd "$WORK/apps/9999" && ditto -c -k --keepParent StackNest.app "$ZIP_DIR/StackNest-9999.zip")

# --- 5. Signed appcast for 9999 (the app requires a signed feed: SURequireSignedFeed).
cp "$NOTES_HTML" "$ZIP_DIR/StackNest-9999.html"     # same base name as the zip: generate_appcast picks it up
"$GENERATE_APPCAST" --ed-key-file "$TEST_KEY" --download-url-prefix "$FEED_BASE" --embed-release-notes "$ZIP_DIR" \
    >"$WORK/logs/generate_appcast.log" 2>&1 || die "generate_appcast failed (see $WORK/logs/generate_appcast.log)"
if grep -qi 'warning' "$WORK/logs/generate_appcast.log"; then
    die "generate_appcast warned (e.g. the key differs from SUPublicEDKey); see $WORK/logs/generate_appcast.log"
fi
GOOD="$ZIP_DIR/appcast.xml"
grep -q '<!-- sparkle-signatures:' "$GOOD" || die "generated appcast is not signed: $GOOD"
[[ "$(grep -o '<section data-sparkle-version="9999">' "$GOOD" | wc -l | tr -d ' ')" == 2 ]] \
    || die "generated appcast does not hold the release notes (Japanese and English): $GOOD"
cp "$GOOD" "$OUT/appcast.xml"
cp "$ZIP_DIR/StackNest-9999.zip" "$OUT/StackNest-9999.zip"

# Python helpers for the fixtures (stdlib only; run isolated).
strip_feed_signature() {
    python3 -I - "$1" <<'PY'
import re, sys
p = sys.argv[1]
text = open(p, encoding="utf-8").read()
new, n = re.subn(r"\n?<!-- sparkle-signatures:.*?-->\n?", "\n", text, flags=re.S)
if n != 1:
    sys.exit(f"expected exactly one sparkle-signatures block, found {n}: {p}")
open(p, "w", encoding="utf-8").write(new)
PY
}
enclosure_signature() {
    python3 -I - "$1" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
sigs = re.findall(r'sparkle:edSignature="([^"]+)"', text)
if len(sigs) != 1:
    sys.exit(f"expected exactly one enclosure signature, found {len(sigs)}")
print(sigs[0])
PY
}
replace_enclosure_signature() {
    python3 -I - "$1" "$2" <<'PY'
import re, sys
p, sig = sys.argv[1], sys.argv[2]
text = open(p, encoding="utf-8").read()
new, n = re.subn(r'sparkle:edSignature="[^"]+"', f'sparkle:edSignature="{sig}"', text)
if n != 1:
    sys.exit(f"expected exactly one enclosure signature, found {n}: {p}")
open(p, "w", encoding="utf-8").write(new)
PY
}

# --- 6. Negative fixture: feed signed with the test key, but the zip's edSignature made with the other key.
WRONG="$OUT/negative-wrong-key"
mkdir -p "$WRONG"
chmod 755 "$WRONG"
cp "$OUT/StackNest-9999.zip" "$WRONG/StackNest-9999.zip"
cp "$GOOD" "$WRONG/appcast.xml"
OTHER_SIG="$("$SIGN_UPDATE" --ed-key-file "$OTHER_KEY" -p "$WRONG/StackNest-9999.zip")" || die "sign_update (other key) failed"
replace_enclosure_signature "$WRONG/appcast.xml" "$OTHER_SIG"
strip_feed_signature "$WRONG/appcast.xml"
"$SIGN_UPDATE" --ed-key-file "$TEST_KEY" "$WRONG/appcast.xml" >"$WORK/logs/sign-wrong-key-feed.log" 2>&1 \
    || die "re-signing the wrong-key feed failed"

# --- 7. Negative fixture: the good feed with its signature removed.
UNSIGNED="$OUT/negative-unsigned-appcast"
mkdir -p "$UNSIGNED"
chmod 755 "$UNSIGNED"
cp "$OUT/StackNest-9999.zip" "$UNSIGNED/StackNest-9999.zip"
cp "$GOOD" "$UNSIGNED/appcast.xml"
strip_feed_signature "$UNSIGNED/appcast.xml"
! grep -q 'sparkle-signatures' "$UNSIGNED/appcast.xml" || die "unsigned fixture still has a signature"

# --- 8. Expectations, checked with the test key (what the 9998 app trusts).
verify() { "$SIGN_UPDATE" --ed-key-file "$TEST_KEY" --verify "$@" >/dev/null 2>&1; }
expect_ok() { verify "${@:2}" || die "expected to verify: $1"; log "verified: $1"; }
expect_ng() { if verify "${@:2}"; then die "expected NOT to verify: $1"; fi; log "rejected as expected: $1"; }
# Read each signature first: inside an argument a failing $(…) is ignored, and an empty signature would make
# expect_ng pass for the wrong reason.
GOOD_SIG="$(enclosure_signature "$OUT/appcast.xml")" || die "cannot read the enclosure signature of $OUT/appcast.xml"
[[ -n "$GOOD_SIG" ]] || die "empty enclosure signature in $OUT/appcast.xml"
WRONG_SIG="$(enclosure_signature "$WRONG/appcast.xml")" || die "cannot read the enclosure signature of $WRONG/appcast.xml"
[[ -n "$WRONG_SIG" ]] || die "empty enclosure signature in $WRONG/appcast.xml"
UNSIGNED_SIG="$(enclosure_signature "$UNSIGNED/appcast.xml")" || die "cannot read the enclosure signature of $UNSIGNED/appcast.xml"
[[ -n "$UNSIGNED_SIG" ]] || die "empty enclosure signature in $UNSIGNED/appcast.xml"
expect_ok "good feed signature" "$OUT/appcast.xml"
expect_ok "good zip signature" "$OUT/StackNest-9999.zip" "$GOOD_SIG"
expect_ok "wrong-key fixture: feed signature" "$WRONG/appcast.xml"
expect_ng "wrong-key fixture: zip signature" "$WRONG/StackNest-9999.zip" "$WRONG_SIG"
expect_ng "unsigned fixture: feed signature" "$UNSIGNED/appcast.xml"
expect_ok "unsigned fixture: zip signature" "$UNSIGNED/StackNest-9999.zip" "$UNSIGNED_SIG"
grep -Fq "url=\"${FEED_BASE}StackNest-9999.zip\"" "$OUT/appcast.xml" || die "enclosure URL is not ${FEED_BASE}StackNest-9999.zip"

# --- 9. README.
HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)"
DIRTY="$(git -C "$REPO" status --porcelain --untracked-files=no | head -1)"
{
    echo "StackNest update smoke builds (test key and test feed; do not distribute)"
    echo
    echo "Made:        $(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "Source:      $HEAD_SHA${DIRTY:+ (with uncommitted changes)}"
    echo "Feed base:   $FEED_BASE"
    echo "SUFeedURL:   $FEED_URL"
    echo "Test public key (SUPublicEDKey of both builds): $TEST_PUB"
    echo "Builds:      9998 = 0.18.0-smoke.1 (install/StackNest-9998.zip), 9999 = 0.18.0-smoke.2 (offered by every appcast)"
    echo
    echo "Serve ONE of these directories at the feed base URL (the app always reads <feed base>/appcast.xml):"
    echo "  $OUT                              good update (feed and zip signed with the test key)"
    echo "  $WRONG         feed signed with the test key, zip edSignature from another key -> must be rejected"
    echo "  $UNSIGNED  zip signature valid, feed signature removed -> must be rejected"
    echo
    echo "Not served: keys in $KEYS, signed apps and logs in $WORK."
    echo
    echo "Files (sha256):"
    (cd "$OUT" && find . -type f ! -name README.txt | sort | while read -r f; do
        printf '  %s  %s\n' "$(shasum -a 256 "$f" | awk '{print $1}')" "${f#./}"
    done)
} >"$OUT/README.txt"
chmod -R a+rX "$OUT"

log "done: $OUT"
cat "$OUT/README.txt"
