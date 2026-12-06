#!/bin/bash
#
# fetch-sparkle-tools.sh
#
# 更新の署名と appcast の生成に使う Sparkle のコマンドラインツール
# （generate_keys / generate_appcast / sign_update）を、版と sha256 を固定して用意する。
# アーカイブは ~/Library/Caches/StackNest/ に置いて使い回し、ツールは実行のたびに新しい一時の場所
# （mktemp -d）へ展開する。成功すると標準出力にその bin ディレクトリ（SPARKLE_BIN）のパスを 1 行だけ書く。
#
#   SPARKLE_BIN="$(Scripts/release/fetch-sparkle-tools.sh)"
#
# 安全設計:
#   - 取得したアーカイブの sha256 が固定値と一致しなければ、展開せずに非ゼロで止まる。
#   - 展開済みのツールは再利用しない（キャッシュは利用者が書ける場所で、これらのツールにはキーチェーンの
#     鍵を使う許可を出すため）。毎回、確かめたアーカイブから新しい一時の場所へ展開する。
#   - 展開するのは一時の場所へ写したアーカイブで、その写しの sha256 を確かめ直してから展開する。
#   - 一時の場所は消さずに残す（OS の一時ファイルの掃除に任せる）。

set -euo pipefail

SPARKLE_VERSION="2.10.1"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"

CACHE_ROOT="${HOME}/Library/Caches/StackNest"
ARCHIVE="${CACHE_ROOT}/Sparkle-${SPARKLE_VERSION}.tar.xz"
TOOLS=(generate_keys generate_appcast sign_update)

log() { echo "fetch-sparkle-tools: $*" >&2; }
die() { log "error: $*"; exit 1; }

sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }

mkdir -p "$CACHE_ROOT" || die "cannot create ${CACHE_ROOT}"

# The archive is the only thing cached; fetch it again when it is missing or no longer matches the pinned hash.
if [[ ! -f "$ARCHIVE" ]] || [[ "$(sha_of "$ARCHIVE")" != "$SPARKLE_SHA256" ]]; then
    log "downloading ${SPARKLE_URL}"
    TMP_ARCHIVE="$(mktemp "${CACHE_ROOT}/Sparkle-${SPARKLE_VERSION}.XXXXXX")"
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "$TMP_ARCHIVE" "$SPARKLE_URL"; then
        rm -f "$TMP_ARCHIVE"
        die "download failed (partial file ${TMP_ARCHIVE} removed)"
    fi
    actual="$(sha_of "$TMP_ARCHIVE")"
    if [[ "$actual" != "$SPARKLE_SHA256" ]]; then
        rm -f "$TMP_ARCHIVE"
        die "sha256 mismatch: expected ${SPARKLE_SHA256}, got ${actual} (file ${TMP_ARCHIVE} removed)"
    fi
    mv -f "$TMP_ARCHIVE" "$ARCHIVE"
    log "sha256 verified"
fi

# A fresh, private stage on every run: never trust a previously extracted (user-writable) tree.
TMP_ROOT="${TMPDIR:-/tmp}"
STAGE="$(mktemp -d "${TMP_ROOT%/}/stacknest-sparkle-${SPARKLE_VERSION}.XXXXXX")" || die "cannot create a stage directory"
cp "$ARCHIVE" "$STAGE/Sparkle.tar.xz" || die "cannot copy the archive to ${STAGE}"
actual="$(sha_of "$STAGE/Sparkle.tar.xz")"
[[ "$actual" == "$SPARKLE_SHA256" ]] || die "sha256 mismatch of the staged copy: expected ${SPARKLE_SHA256}, got ${actual}"
mkdir "$STAGE/sparkle" || die "cannot create ${STAGE}/sparkle"
tar -xJf "$STAGE/Sparkle.tar.xz" -C "$STAGE/sparkle" || die "extraction failed (stage left at ${STAGE})"

SPARKLE_BIN="$STAGE/sparkle/bin"
for t in "${TOOLS[@]}"; do
    [[ -x "${SPARKLE_BIN}/${t}" ]] || die "extracted archive lacks ${t} in ${SPARKLE_BIN}"
done
log "Sparkle ${SPARKLE_VERSION} extracted to ${STAGE}"
echo "$SPARKLE_BIN"
