#!/bin/bash
#
# sign-app.sh
#
# 配布する StackNest.app を内側から外へ署名する（CI の release.yml と dist への配置で共用）。
#
#   Scripts/release/sign-app.sh <StackNest.app> [identity]
#
# identity の既定は「StackNest Self-Signed」（login keychain の自己署名証明書。
# `security find-identity -v` には出ないが codesign -s は通る）。試験では ad-hoc の "-" を渡す。
#
# 手順:
#   1. Sparkle.framework の XPCServices（Downloader.xpc・Installer.xpc）と最上位の symlink を外す
#      （StackNest は sandbox ではないので使わない。spec §4.2）
#   2. Contents/Frameworks 直下の dylib。Apple が署名したもの（Xcode が置く libswiftCompatibilitySpan など。
#      `anchor apple` を満たすもの）は Apple の署名のまま残し、それ以外を署名する
#   3. Sparkle の Autoupdate → Updater.app → Sparkle.framework
#   4. Contents/Helpers/stacknest-cli
#   5. app 本体
#   それぞれ `codesign --force --options runtime --timestamp=none --sign <identity>`。
#   --deep では署名しない（内側の部品を 1 つずつ署名する）。entitlements は引き継がない
#   （--preserve-metadata を使わない。xcodebuild の ad-hoc 署名が入れる get-task-allow を落とすため）。
#   app だけに Scripts/release/StackNest.entitlements（com.apple.security.cs.disable-library-validation）
#   を付ける。自己署名には Team ID が無く、Hardened Runtime の library validation が Sparkle.framework を
#   拒むため（M4 での確認 2026-12-04）。内側の部品には entitlements を付けない。
#   6. codesign --verify --deep --strict で確かめる。
#
# 署名後の検査は check-release-app.sh。

set -euo pipefail
unset CDPATH   # a relative path given to cd must never be looked up elsewhere (the checks below compare paths)

log() { echo "sign-app: $*" >&2; }
die() { log "error: $*"; exit 1; }

[[ $# -ge 1 && $# -le 2 ]] || die "usage: sign-app.sh <StackNest.app> [identity]"
APP="${1%/}"
IDENTITY="${2:-StackNest Self-Signed}"
ENTITLEMENTS="$(cd -- "$(dirname -- "$0")" >/dev/null && pwd)/StackNest.entitlements"

CONTENTS="$APP/Contents"
FRAMEWORKS="$CONTENTS/Frameworks"
SPARKLE="$FRAMEWORKS/Sparkle.framework"
SPARKLE_B="$SPARKLE/Versions/B"
AUTOUPDATE="$SPARKLE_B/Autoupdate"
UPDATER="$SPARKLE_B/Updater.app"
HELPER="$CONTENTS/Helpers/stacknest-cli"
XPC_DIR="$SPARKLE_B/XPCServices"
XPC_LINK="$SPARKLE/XPCServices"

[[ -d "$APP" ]] || die "app not found: $APP"
[[ -f "$ENTITLEMENTS" ]] || die "entitlements file not found: $ENTITLEMENTS"
[[ -f "$CONTENTS/Info.plist" ]] || die "Info.plist not found in $APP"
# No directory on the way to XPCServices may be a symlink (Contents, Frameworks, Sparkle.framework,
# Versions, B): the XPCServices removal below must never follow a link out of the app.
for dir in "$CONTENTS" "$FRAMEWORKS" "$SPARKLE" "$SPARKLE/Versions" "$SPARKLE_B"; do
    [[ ! -L "$dir" ]] || die "refusing a symlink on the way to Sparkle's XPCServices: $dir"
done
[[ -d "$SPARKLE_B" ]] || die "Sparkle.framework/Versions/B not found: $SPARKLE_B"
[[ -f "$AUTOUPDATE" ]] || die "Sparkle Autoupdate not found: $AUTOUPDATE"
[[ -d "$UPDATER" ]] || die "Sparkle Updater.app not found: $UPDATER"
[[ -f "$HELPER" ]] || die "helper not found: $HELPER (copy the universal stacknest-cli in first)"

sign() {
    log "signing $1"
    codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$@"
}

# 1. Drop Sparkle's XPC services. Remove only this exact directory, and only when it is a real
#    directory (never follow a symlink); the top-level link becomes dangling and is removed too.
if [[ -e "$XPC_DIR" || -L "$XPC_DIR" ]]; then
    case "$XPC_DIR" in
        */Sparkle.framework/Versions/B/XPCServices) ;;
        *) die "refusing to remove unexpected path: $XPC_DIR" ;;
    esac
    [[ -d "$XPC_DIR" && ! -L "$XPC_DIR" ]] || die "XPCServices is not a plain directory: $XPC_DIR"
    for dir in "$CONTENTS" "$FRAMEWORKS" "$SPARKLE" "$SPARKLE/Versions" "$SPARKLE_B"; do
        [[ ! -L "$dir" ]] || die "refusing to remove through a symlink: $dir"
    done
    # The physical location must be inside the physical app, at exactly this place.
    app_phys="$(cd -- "$APP" >/dev/null && pwd -P)" || die "cannot resolve $APP"
    xpc_phys="$(cd -- "$XPC_DIR" >/dev/null && pwd -P)" || die "cannot resolve $XPC_DIR"
    [[ "$xpc_phys" == "$app_phys/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" ]] \
        || die "refusing to remove $XPC_DIR: it resolves to $xpc_phys, outside $app_phys/Contents/Frameworks/Sparkle.framework/Versions/B"
    log "removing $XPC_DIR"
    rm -r "$XPC_DIR"
fi
if [[ -L "$XPC_LINK" ]]; then
    rm "$XPC_LINK"
elif [[ -e "$XPC_LINK" ]]; then
    die "XPCServices at the framework root is not a symlink: $XPC_LINK"
fi

# 2. Loose dylibs next to the frameworks (e.g. Swift back-deployment libraries).
if [[ -d "$FRAMEWORKS" ]]; then
    for item in "$FRAMEWORKS"/*; do
        case "$item" in
            "$SPARKLE") ;;
            *.dylib)
                # Keep Apple's own signature (e.g. libswiftCompatibilitySpan): library validation always
                # allows Apple-signed code, while our self-signed identity has no Team ID.
                if codesign --verify -R='anchor apple' "$item" >/dev/null 2>&1; then
                    log "kept with Apple's signature: $item"
                else
                    sign "$item"
                fi
                ;;
            *) die "unexpected item in Contents/Frameworks (sign-app.sh does not know how to sign it): $item" ;;
        esac
    done
fi

# 3. Sparkle, inside out.
sign "$AUTOUPDATE"
sign "$UPDATER"
sign "$SPARKLE"

# 4. Helper, 5. the app itself. Nothing is carried over (no --preserve-metadata); only the app gets
#    StackNest.entitlements (disable-library-validation, so it can load the self-signed Sparkle).
sign "$HELPER"
sign "$APP" --entitlements "$ENTITLEMENTS"

# 6. Verify the whole bundle.
codesign --verify --deep --strict "$APP" || die "codesign --verify --deep --strict failed for $APP"
log "signed $APP with ${IDENTITY}"
