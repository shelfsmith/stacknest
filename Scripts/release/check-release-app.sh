#!/bin/bash
#
# check-release-app.sh
#
# 配布する StackNest.app が出してよい形かを確かめる（CI の release.yml と dist への配置で共用）。
# sign-app.sh で署名した後に実行する。
#
#   Scripts/release/check-release-app.sh <StackNest.app> [--allow-test-feed]
#
# 確かめること（違うものはすべて理由を出し、1 つでもあれば 1 で終わる）:
#   1. codesign --verify --deep --strict が通る
#   2. app・Sparkle の Autoupdate・Updater.app・Sparkle.framework・helper と、Contents の下の
#      すべての Mach-O が Authority=StackNest Self-Signed で署名されている（例外は 1 つだけ: 名前の挙がって
#      いない内側の Mach-O のうち `anchor apple` を満たす、Apple が署名したもの。3・4 も同じ）
#   3. それらの flags に runtime（Hardened Runtime）がある
#   4. entitlements: app は Scripts/release/StackNest.entitlements と同じもの（disable-library-validation
#      = true の 1 つだけ。get-task-allow もほかのキーも無い）。ほかの部品と Mach-O は entitlements なし
#   2〜4 は arch の slice ごとに確かめる（Universal の署名は slice ごとにあり、-a なしでは手元の arch の
#      slice しか見えない）。フォルダの部品は主実行ファイルの arch、ファイルの部品はそのファイルの arch
#   5. Sparkle の XPCServices が無い
#   6. Info.plist の Sparkle のキーが決めた値（spec §4.2）。SUPublicEDKey は
#      Scripts/release/sparkle-public-key.txt と一致。--allow-test-feed のときだけ
#      SUFeedURL と SUPublicEDKey に別の値を許す（ほかのキーは同じく確かめる）
#   2'. --allow-adhoc でないときは、2 の部品と Mach-O のそれぞれが designated-requirement.txt の
#      `certificate leaf = H"…"` を満たす（codesign --verify -R。名前だけ同じ別の証明書を拒む。
#      Apple が署名したものは 2 の例外のまま、この確かめも飛ばす）
#   7. 主バイナリ・helper・Sparkle の Versions/B/Sparkle・Autoupdate・Updater.app の実行ファイルが
#      x86_64 と arm64 の両方を持つ
#   8. app の designated requirement が Scripts/release/designated-requirement.txt と完全に一致し、
#      app の署名がその requirement を実際に満たす（codesign --verify -R）。文字の一致だけでは、
#      -r で好きな requirement を書き込んだ ad-hoc の署名も通ってしまう
#      （証明書の名前だけでなく leaf のハッシュまで見る。同じ名前で作り直した証明書や取り違えた
#      secret で署名すると designated requirement が変わり、利用者の TCC の許可が失効するため）
#   9. Contents の下のどの Mach-O にも、どの arch にも、カバレッジの計装が無い（`__llvm_prf` の節も
#      `__profc_` の記号も。strip されて記号が無くても節で見つける）。Apple が署名したものも例外にしない
#      （xcodebuild の自動のスキームは Release でも CLANG_COVERAGE_MAPPING=YES を合成する。G70）
#
# 道具の失敗は NG にする（codesign -d・otool・nm・lipo が失敗したら「何も無い」とみなさず理由を出す）。
#
# --allow-adhoc は Scripts/tests/test_release_scripts.py 専用（本物の証明書の無い試験で
# ad-hoc 署名を Authority の代わりに認め、8 を飛ばす）。リリースや dist の確認では付けない。
# 環境変数 STACKNEST_TEST_DR_FILE も試験専用（8 で比べる期待値のファイルを差し替える）。設定されていると
# 「TEST MODE」の行を出す。publish-release.sh は最初にこの変数を消す。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KEY_FILE="$SCRIPT_DIR/sparkle-public-key.txt"
ENT_FILE="$SCRIPT_DIR/StackNest.entitlements"
DR_FILE="${STACKNEST_TEST_DR_FILE:-$SCRIPT_DIR/designated-requirement.txt}"
if [[ -n "${STACKNEST_TEST_DR_FILE:-}" ]]; then
    echo "check-release-app: TEST MODE: STACKNEST_TEST_DR_FILE=$STACKNEST_TEST_DR_FILE replaces designated-requirement.txt (never for a release)" >&2
fi
AUTHORITY="StackNest Self-Signed"
FEED_URL="https://github.com/shelfsmith/stacknest/releases/latest/download/appcast.xml"

usage() { echo "usage: check-release-app.sh <StackNest.app> [--allow-test-feed]" >&2; exit 2; }

APP=""
ALLOW_TEST_FEED=0
ALLOW_ADHOC=0
for arg in "$@"; do
    case "$arg" in
        --allow-test-feed) ALLOW_TEST_FEED=1 ;;
        --allow-adhoc) ALLOW_ADHOC=1 ;;
        -*) usage ;;
        *) [[ -z "$APP" ]] || usage; APP="${arg%/}" ;;
    esac
done
[[ -n "$APP" ]] || usage
[[ -d "$APP" ]] || { echo "check-release-app: NG: app not found: $APP" >&2; exit 1; }

CONTENTS="$APP/Contents"
INFO="$CONTENTS/Info.plist"
SPARKLE="$CONTENTS/Frameworks/Sparkle.framework"
SPARKLE_B="$SPARKLE/Versions/B"
HELPER="$CONTENTS/Helpers/stacknest-cli"

FAILURES=0
fail() { echo "check-release-app: NG: $*" >&2; FAILURES=$((FAILURES + 1)); }

# 1. Seal of the whole bundle.
if ! out="$(codesign --verify --deep --strict "$APP" 2>&1)"; then
    fail "codesign --verify --deep --strict failed: $out"
fi

# Entitlements as compact JSON ("{}" when there are none), for exact comparison.
ents_json() {
    if [[ -z "$1" ]]; then
        echo "{}"
        return
    fi
    local tmp
    tmp="$(mktemp "${TMPDIR:-/tmp}/check-release-ents.XXXXXX")"
    printf '%s' "$1" >"$tmp"
    plutil -convert json -o - "$tmp" 2>/dev/null || echo "<unreadable>"
    rm -f "$tmp"
}
if [[ -f "$ENT_FILE" ]]; then
    WANT_APP_ENTS="$(plutil -convert json -o - "$ENT_FILE" 2>/dev/null || echo "<unreadable $ENT_FILE>")"
else
    WANT_APP_ENTS="<missing $ENT_FILE>"
    fail "entitlements file not found: $ENT_FILE"
fi

# The certificate leaf clause of the release requirement, checked on every part below (step 8 checks the
# whole requirement on the app only, and -R is not evaluated on nested code).
LEAF_REQ=""
if [[ $ALLOW_ADHOC -eq 0 ]]; then
    LEAF_REQ="$(grep -oE 'certificate leaf = H"[0-9A-Fa-f]{40}"' "$DR_FILE" 2>/dev/null | head -1 || true)"
    [[ -n "$LEAF_REQ" ]] || fail "no 'certificate leaf = H\"…\"' clause in $DR_FILE"
fi

# 2-4. Signature of each part, read slice by slice: a universal binary carries one signature per arch, and
# without -a codesign shows only the host's slice. A folder part (app, framework, Updater.app) takes the
# archs of its main executable (codesign's Executable=), a file part its own. A failing `codesign -d` is
# NG, not "nothing to report": a part without entitlements still exits 0 with empty output.
check_code() {
    local part="$1" info exe archs arch ents
    if ! info="$(codesign -dvvv "$part" 2>&1)"; then
        fail "not signed: $part ($info)"
        return
    fi
    if [[ -n "$LEAF_REQ" ]] && ! codesign --verify "-R=$LEAF_REQ" "$part" >/dev/null 2>&1; then
        fail "$part does not satisfy $LEAF_REQ"
    fi
    exe="$(sed -n 's/^Executable=//p' <<<"$info" | head -1)"
    [[ -n "$exe" ]] || exe="$part"
    if ! archs="$(lipo -archs "$exe" 2>/dev/null)" || [[ -z "$archs" ]]; then
        fail "lipo failed: $exe"
        return
    fi
    for arch in $archs; do
        if ! info="$(codesign -d --verbose=4 -a "$arch" "$part" 2>&1)"; then
            fail "cannot read signature ($arch): $part ($info)"
            continue
        fi
        if ! grep -Fxq "Authority=$AUTHORITY" <<<"$info"; then
            if [[ $ALLOW_ADHOC -eq 1 ]] && grep -Fxq "Signature=adhoc" <<<"$info"; then
                :
            else
                fail "not signed by Authority=$AUTHORITY ($arch): $part"
            fi
        fi
        if ! grep -E '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime[^)]*\)' <<<"$info" >/dev/null; then
            fail "hardened runtime flag (runtime) missing ($arch): $part"
        fi
        if ! ents="$(codesign -d --entitlements - --xml -a "$arch" "$part" 2>/dev/null)"; then
            fail "cannot read entitlements ($arch): $part"
            continue
        fi
        if grep -Fq "com.apple.security.get-task-allow" <<<"$ents"; then
            fail "com.apple.security.get-task-allow is present ($arch): $part"
        fi
        if [[ "$part" == "$APP" ]]; then
            [[ "$(ents_json "$ents")" == "$WANT_APP_ENTS" ]] \
                || fail "entitlements of the app must be exactly $WANT_APP_ENTS, got $(ents_json "$ents") ($arch): $part"
        elif [[ -n "$ents" ]]; then
            fail "unexpected entitlements (only the app may have them) $(ents_json "$ents") ($arch): $part"
        fi
    done
}

PARTS=("$APP" "$HELPER" "$SPARKLE" "$SPARKLE_B/Autoupdate" "$SPARKLE_B/Updater.app")
for part in "${PARTS[@]}"; do
    if [[ -e "$part" ]]; then
        check_code "$part"
    else
        fail "missing: $part"
    fi
done
# Every other Mach-O under Contents, so nothing unlisted keeps another signer. The main executables
# of the parts above were checked with their bundle. All files are looked at, not only executable
# ones (a dylib copied without its mode bits is still code); `file` adds one extra line per slice
# of a universal binary, which is skipped.
EXE="$(plutil -extract CFBundleExecutable raw -o - "$INFO" 2>/dev/null || echo StackNest)"
CHECKED="|$CONTENTS/MacOS/$EXE|$HELPER|$SPARKLE_B/Sparkle|$SPARKLE_B/Autoupdate|"
for f in "$SPARKLE_B"/Updater.app/Contents/MacOS/*; do CHECKED="$CHECKED$f|"; done
while IFS= read -r line; do
    path="${line%%|*}"
    case "$path" in *" (for architecture "*) continue ;; esac
    case "$CHECKED" in *"|$path|"*) continue ;; esac
    case "${line#*|}" in
        *Mach-O*)
            # The one exception: nested code that Apple signed (e.g. libswiftCompatibilitySpan) keeps
            # Apple's signature, which library validation always allows.
            if codesign --verify -R='anchor apple' "$path" >/dev/null 2>&1; then
                continue
            fi
            check_code "$path"
            ;;
    esac
done < <(find "$CONTENTS" -type f -print0 | xargs -0 file -N -F '|' --)

# 9. No coverage instrumentation in any Mach-O under Contents (any arch), Apple-signed ones included.
# The section catches stripped binaries. No `grep -q`: with pipefail an early exit SIGPIPEs otool/nm into a miss.
# A failing otool/nm is NG (a tool that cannot read the file proves nothing). The output is piped, not kept in
# a variable (nm -a of the main binary is large); PIPESTATUS gives the tool's and grep's exit codes.
while IFS= read -r line; do
    path="${line%%|*}"
    case "$path" in *" (for architecture "*) continue ;; esac
    case "${line#*|}" in
        *Mach-O*)
            otool -arch all -l "$path" 2>/dev/null | grep 'sectname __llvm_prf' >/dev/null
            otool_st=("${PIPESTATUS[@]}")
            nm -arch all -a "$path" 2>/dev/null | grep '__profc_' >/dev/null
            nm_st=("${PIPESTATUS[@]}")
            if [[ ${otool_st[0]} -ne 0 ]]; then
                fail "cannot inspect for coverage instrumentation (otool failed): $path"
            elif [[ ${nm_st[0]} -ne 0 ]]; then
                fail "cannot inspect for coverage instrumentation (nm failed): $path"
            elif [[ ${otool_st[1]} -eq 0 || ${nm_st[1]} -eq 0 ]]; then
                fail "coverage instrumentation in $path"
            fi
            ;;
    esac
done < <(find "$CONTENTS" -type f -print0 | xargs -0 file -N -F '|' --)

# 5. Sparkle's XPC services must not ship.
if [[ -e "$SPARKLE_B/XPCServices" || -L "$SPARKLE_B/XPCServices" || -L "$SPARKLE/XPCServices" ]]; then
    fail "Sparkle XPCServices must be removed: $SPARKLE_B/XPCServices"
fi

# 6. Sparkle keys in Info.plist.
plist_value() {
    # Prints the value element of a top-level key (e.g. <true/>, <string>…</string>); empty if absent.
    plutil -extract "$1" xml1 -o - "$INFO" 2>/dev/null | sed -n '4p'
}
expect_key() {
    local key="$1" want="$2" got
    got="$(plist_value "$key")"
    [[ "$got" == "$want" ]] || fail "Info.plist $key is '${got:-absent}', expected '$want'"
}
expect_absent() {
    [[ -z "$(plist_value "$1")" ]] || fail "Info.plist must not have $1"
}
if [[ ! -f "$INFO" ]]; then
    fail "Info.plist not found: $INFO"
else
    if [[ $ALLOW_TEST_FEED -eq 1 ]]; then
        [[ "$(plist_value SUFeedURL)" == "<string>"?*"</string>" ]] || fail "Info.plist SUFeedURL is missing or not a string"
        [[ "$(plist_value SUPublicEDKey)" == "<string>"?*"</string>" ]] || fail "Info.plist SUPublicEDKey is missing or not a string"
    else
        expect_key SUFeedURL "<string>$FEED_URL</string>"
        if [[ -s "$KEY_FILE" ]]; then
            expect_key SUPublicEDKey "<string>$(tr -d '[:space:]' <"$KEY_FILE")</string>"
        else
            fail "public key file missing or empty: $KEY_FILE"
        fi
    fi
    expect_key SUVerifyUpdateBeforeExtraction "<true/>"
    expect_key SURequireSignedFeed "<true/>"
    expect_key SUSignedFeedFailureExpirationInterval "<integer>0</integer>"
    expect_key SUEnableAutomaticChecks "<true/>"
    expect_key SUAllowsAutomaticUpdates "<false/>"
    expect_key SUAllowsPackageUpdates "<false/>"
    expect_key SUEnableSystemProfiling "<false/>"
    expect_key SUEnableJavaScript "<false/>"
    expect_absent SUEnableInstallerLauncherService
    expect_absent SUEnableDownloaderService
    expect_absent SURequireFeedBundleIdentifier
fi

# 7. Universal binaries.
check_archs() {
    local bin="$1" archs
    if [[ ! -f "$bin" ]]; then
        fail "missing: $bin"
        return
    fi
    if ! archs="$(lipo -archs "$bin" 2>/dev/null)"; then
        fail "lipo failed: $bin"
        return
    fi
    for a in x86_64 arm64; do
        [[ " $archs " == *" $a "* ]] || fail "$bin lacks $a (has: ${archs:-none})"
    done
}
check_archs "$CONTENTS/MacOS/$EXE"
check_archs "$HELPER"
# Sparkle is loaded by the app and runs the update: a thinned part breaks launching or updating on one arch.
check_archs "$SPARKLE_B/Sparkle"
check_archs "$SPARKLE_B/Autoupdate"
UPDATER_EXE="$(plutil -extract CFBundleExecutable raw -o - "$SPARKLE_B/Updater.app/Contents/Info.plist" 2>/dev/null || true)"
if [[ -n "$UPDATER_EXE" && "$UPDATER_EXE" != */* ]]; then
    check_archs "$SPARKLE_B/Updater.app/Contents/MacOS/$UPDATER_EXE"
else
    fail "cannot read CFBundleExecutable of $SPARKLE_B/Updater.app"
fi

# 8. Designated requirement of the app (identifier + certificate leaf hash), not just the name.
if [[ $ALLOW_ADHOC -eq 0 ]]; then
    if [[ ! -s "$DR_FILE" ]]; then
        fail "designated requirement file missing or empty: $DR_FILE"
    else
        want_dr="$(sed -n '1p' "$DR_FILE")"
        got_dr="$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^\(# \)\{0,1\}designated => //p')"
        [[ "$got_dr" == "$want_dr" ]] \
            || fail "designated requirement is '${got_dr:-none}', expected '$want_dr' (from $DR_FILE)"
        # The text can be declared with -r by any signer; the signature must actually satisfy it.
        if ! out="$(codesign --verify "-R=$want_dr" "$APP" 2>&1)"; then
            fail "the app does not satisfy its designated requirement '$want_dr' (from $DR_FILE): $out"
        fi
    fi
fi

if [[ $FAILURES -gt 0 ]]; then
    echo "check-release-app: $FAILURES problem(s) in $APP" >&2
    exit 1
fi
if [[ $ALLOW_ADHOC -eq 1 ]]; then
    echo "check-release-app: OK (test mode --allow-adhoc: ad-hoc accepted, designated requirement not checked) $APP"
else
    echo "check-release-app: OK $APP"
fi
