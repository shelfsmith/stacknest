#!/bin/bash
#
# check-build-monotonic.sh
#
# ビルドの番号（CFBundleVersion）が、公開中の appcast の最大の sparkle:version より大きいかを確かめる。
# release.yml がビルドの前に使う（大きくないと、40 分かけた下書きを publish-release.sh が拒むため）。
#
#   Scripts/release/check-build-monotonic.sh <build> <feed-url>
#
# 規則は publish-release.sh の appcast_info と同じ（共有のファイルには切り出さない。
# Scripts/tests/test_publish_release.py が同じ appcast で両者の判定が一致することを確かめる）:
#   - フィードは取ってきたデータなので、標準ライブラリの XML パーサーを隔離モードで使う。DOCTYPE/ENTITY は拒む
#   - 各 item の sparkle:version（要素、無ければ enclosure の属性）がすべて整数のときだけ、その最大と比べる
#   - 先頭の 0 は 10 進で読む（"010" は 10）
# 0.18.0 は公開済みなので、フィードが無い（404）のは履歴が落ちた状態であり、常に 1 とする。
#
# 終了コード: 0 = 公開中の最大より大きい / 1 = 大きくない・読めない・404・取れない / 2 = 使い方の誤り

set -euo pipefail

log() { echo "check-build-monotonic: $*" >&2; }
fail() { echo "check-build-monotonic: NG: $*" >&2; exit 1; }
usage() { echo "usage: check-build-monotonic.sh <build> <feed-url>" >&2; exit 2; }

[[ $# -eq 2 ]] || usage
build="$1"
feed="$2"
[[ "${build}" =~ ^[0-9]+$ ]] || fail "ビルドの番号（${build}）が整数ではありません"
[[ "${feed}" == https://* ]] || fail "フィードの URL（${feed}）が https ではありません"

work="$(mktemp -d "${TMPDIR:-/tmp}/check-build-monotonic.XXXXXX")"
trap 'rm -f "${work}/appcast.xml"; rmdir "${work}" 2>/dev/null || true' EXIT
feed_file="${work}/appcast.xml"

code="$(curl -sSL --proto '=https' --proto-redir '=https' --retry 2 -o "${feed_file}" -w '%{http_code}' "${feed}")" \
    || fail "公開中の appcast（${feed}）を取れませんでした（ネットワーク）"
case "${code}" in
    200) ;;
    404) fail "${feed} が 404 です（公開中の appcast がありません）。0.18.0 から公開しているので、署名済みのフィードの履歴が落ちています" ;;
    *) fail "公開中の appcast の取得が HTTP ${code} でした" ;;
esac

# Same parsing as publish-release.sh's appcast_info (max over every item; "invalid" if any is not a number).
max="$(python3 -I - "${feed_file}" <<'PY'
import re, sys
import xml.etree.ElementTree as ET
SP = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
text = open(sys.argv[1], encoding="utf-8").read()
if re.search(r"<!DOCTYPE|<!ENTITY", text, re.I):
    sys.exit("DOCTYPE/ENTITY in the feed")   # no entity expansion on downloaded data
root = ET.fromstring(text.encode("utf-8"))
items = root.findall("./channel/item")
def version(it):
    v = it.findtext(SP + "version")
    if v is None:
        enc = it.find("enclosure")
        v = enc.get(SP + "version") if enc is not None else None
    return (v or "").strip()
vs = [version(it) for it in items]
print(str(max((int(v) for v in vs), default=0)) if all(v.isdigit() for v in vs) else "invalid")
PY
)" || fail "公開中の appcast を XML として読めません"

[[ "${max}" =~ ^[0-9]+$ ]] || fail "公開中の appcast の sparkle:version が整数ではありません"
# 10#: a leading zero ("010") must not make the number octal (nor "08" a bash error).
(( 10#${build} > 10#${max} )) \
    || fail "CFBundleVersion（${build}）が公開中の最新（${max}）より大きくありません。Info.plist と project.yml の CFBundleVersion を上げてください"
log "CFBundleVersion ${build} > 公開中の ${max}"
