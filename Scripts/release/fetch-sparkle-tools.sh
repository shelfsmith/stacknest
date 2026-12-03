#!/bin/bash
#
# fetch-sparkle-tools.sh
#
# 更新の署名と appcast の生成に使う Sparkle のコマンドラインツール
# （generate_keys / generate_appcast / sign_update）を、版と sha256 を固定して
# ~/Library/Caches/StackNest/sparkle-2.10.1/ に展開する。
# 成功すると標準出力に bin ディレクトリ（SPARKLE_BIN）のパスを 1 行だけ書く。
#
#   SPARKLE_BIN="$(Scripts/release/fetch-sparkle-tools.sh)"
#
# 安全設計:
#   - 取得したアーカイブの sha256 が固定値と一致しなければ、展開せずに非ゼロで止まる。
#   - キャッシュに検証済みのアーカイブと展開済みのツールがあれば、取得せずに再利用する
#     （再利用の前にもアーカイブの sha256 を確かめ直す）。
#   - 展開は同じディレクトリ内の一時ディレクトリで行い、揃ってから mv で置く。

set -euo pipefail

SPARKLE_VERSION="2.10.1"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"

CACHE_ROOT="${HOME}/Library/Caches/StackNest"
ARCHIVE="${CACHE_ROOT}/Sparkle-${SPARKLE_VERSION}.tar.xz"
DEST="${CACHE_ROOT}/sparkle-${SPARKLE_VERSION}"
SPARKLE_BIN="${DEST}/bin"
TOOLS=(generate_keys generate_appcast sign_update)

log() { echo "fetch-sparkle-tools: $*" >&2; }
die() { log "error: $*"; exit 1; }

sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }

tools_present() {
    local t
    for t in "${TOOLS[@]}"; do
        [[ -x "${SPARKLE_BIN}/${t}" ]] || return 1
    done
}

mkdir -p "$CACHE_ROOT" || die "cannot create ${CACHE_ROOT}"

# Reuse the cached copy only when the archive still matches the pinned hash.
if [[ -f "$ARCHIVE" ]] && [[ "$(sha_of "$ARCHIVE")" == "$SPARKLE_SHA256" ]] && tools_present; then
    log "reusing verified Sparkle ${SPARKLE_VERSION} in ${DEST}"
    echo "$SPARKLE_BIN"
    exit 0
fi

if [[ ! -f "$ARCHIVE" ]] || [[ "$(sha_of "$ARCHIVE")" != "$SPARKLE_SHA256" ]]; then
    log "downloading ${SPARKLE_URL}"
    TMP_ARCHIVE="$(mktemp "${CACHE_ROOT}/Sparkle-${SPARKLE_VERSION}.XXXXXX")"
    if ! curl -fsSL --retry 3 -o "$TMP_ARCHIVE" "$SPARKLE_URL"; then
        die "download failed (partial file left at ${TMP_ARCHIVE})"
    fi
    actual="$(sha_of "$TMP_ARCHIVE")"
    if [[ "$actual" != "$SPARKLE_SHA256" ]]; then
        die "sha256 mismatch: expected ${SPARKLE_SHA256}, got ${actual} (file left at ${TMP_ARCHIVE})"
    fi
    mv -f "$TMP_ARCHIVE" "$ARCHIVE"
    log "sha256 verified"
fi

if [[ -e "$DEST" ]]; then
    # An incomplete or stale extraction: move it aside instead of deleting it.
    stale="${DEST}.stale.$(date +%Y%m%d%H%M%S)"
    log "moving incomplete ${DEST} aside to ${stale}"
    mv "$DEST" "$stale"
fi

STAGE="$(mktemp -d "${CACHE_ROOT}/sparkle-${SPARKLE_VERSION}.stage.XXXXXX")"
tar -xJf "$ARCHIVE" -C "$STAGE" || die "extraction failed (stage left at ${STAGE})"
mv "$STAGE" "$DEST"

tools_present || die "extracted archive lacks ${TOOLS[*]} in ${SPARKLE_BIN}"
log "Sparkle ${SPARKLE_VERSION} ready in ${DEST}"
echo "$SPARKLE_BIN"
