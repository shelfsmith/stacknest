#!/bin/bash
#
# publish-release.sh
#
# CI（release.yml）が作った**下書き**のリリースを、作者の Mac で照合してから公開する。
# 安定版では、作者のキーチェーンの EdDSA 鍵（アカウント stacknest）で Sparkle の appcast.xml を作って
# 下書きに添付してから公開する。プレリリースは appcast を作らず、添付もしない（更新の通知に載せない）。
#
#   Scripts/release/publish-release.sh vX.Y.Z           # 安定版（--latest で公開）
#   Scripts/release/publish-release.sh vX.Y.Z-rc.N      # プレリリース（--prerelease で公開）
#
# 手順（spec §5.5）:
#   1. gh の active が shelfsmith か・ログインキーチェーンが使えるか
#   2. 手元のタグのコミットと GitHub のタグのコミットが同じかを確かめる（無ければ git fetch --tags）。
#      タグの下書きがちょうど 1 つ（公開済みのものは無い）で、その添付が zip と sha256 の 2 つだけであることを
#      確かめ（下書きの id を覚える）、zip と sha256 を一時の場所へ取る
#   3. 照合: sha256・gh attestation verify（リポジトリ・release.yml・タグ・タグのコミット）・check-release-app.sh（署名者・
#      Hardened Runtime・Sparkle のキー・Universal など）・CFBundleShortVersionString がタグと一致・
#      CFBundleVersion が今の最新の appcast の sparkle:version より大きい（整数）。今の appcast が無い（404）のは
#      Sparkle の最初の版（SPARKLE_FIRST_VERSION）で、appcast.xml を持つ公開済みのリリースが 1 つも無いときだけ
#   4. 安定版: キーチェーンの公開鍵が Scripts/release/sparkle-public-key.txt と同じかを確かめ、今の最新の
#      appcast.xml の署名を sign_update --verify で確かめてから履歴として渡し、タグのコミットの CHANGELOG.md（日）と
#      CHANGELOG.en.md（英）の節から作った静的な HTML を同梱して generate_appcast で署名する。
#      中身と署名（sign_update --verify）を確かめてから下書きに添付する
#   5. 下書きの id が変わっていないこと・添付が想定どおりであることを確かめてから公開する
#   6. 公開したリリースを読み直し、同じ id・タグで、添付が想定どおり、zip の digest が照合した sha256 と同じかを
#      確かめる。安定版は releases/latest/download/appcast.xml を取り直し、添付したものと同じかを確かめる
#
# 決まり:
#   - gh の書き込みはすべて Scripts/gh-guarded.sh 経由。添付のファイルは作業の場所に cd して相対パスで渡す
#     （番人は引数の絶対パスの中の個人識別子でも止めるため）
#   - 作業は mktemp -d の場所（リポジトリの外）で行い、消さずに残す（場所を表示する）
#   - 鍵はキーチェーンからだけ読む（--ed-key-file は使わない）。generate_appcast を呼ぶ前に、許可の
#     ダイアログが出ることを表示する
#
# 終了コード: 0 = 公開して確かめた / 1 = 止めた（公開の前なら何も書いていない） / 2 = 使い方の誤り

set -euo pipefail
unset GITHUB_TOKEN GH_TOKEN   # they would override the active gh account
unset STACKNEST_TEST_DR_FILE  # test-only override of check-release-app.sh's expected requirement

REPO="shelfsmith/stacknest"
EXPECTED_LOGIN="shelfsmith"
KEY_ACCOUNT="stacknest"
FEED_URL="https://github.com/${REPO}/releases/latest/download/appcast.xml"
# The first release that ships Sparkle: the only version allowed to start without a published feed.
SPARKLE_FIRST_VERSION="0.18.0"
SITE_URL="https://shelfsmith.github.io/stacknest/"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
GUARD="$(cd "$SCRIPT_DIR/.." && pwd)/gh-guarded.sh"
CHECK_APP="$SCRIPT_DIR/check-release-app.sh"
FETCH_TOOLS="$SCRIPT_DIR/fetch-sparkle-tools.sh"
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
PLISTBUDDY=/usr/libexec/PlistBuddy

log() { echo "publish-release: $*" >&2; }
die() { echo "publish-release: 中止: $*" >&2; exit 1; }
usage() { echo "usage: publish-release.sh vX.Y.Z[-prerelease]" >&2; exit 2; }

[[ $# -eq 1 ]] || usage
TAG="$1"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$ ]] || usage
VERSION="${TAG#v}"
PRERELEASE=0
[[ "$VERSION" == *-* ]] && PRERELEASE=1
ZIP="StackNest-${TAG}.zip"
SHA="${ZIP}.sha256"

# --- 1. account and keychain -------------------------------------------------------------------

login="$(gh api user --jq .login 2>/dev/null || true)"
[[ "$login" == "$EXPECTED_LOGIN" ]] \
    || die "gh の active アカウントが '${login:-なし}' です（'$EXPECTED_LOGIN' が必要）。gh auth switch --user $EXPECTED_LOGIN の後にやり直してください"

if ! security show-keychain-info "$LOGIN_KEYCHAIN" >/dev/null 2>&1; then
    {
        echo "publish-release: 中止: ログインキーチェーンが使えません（ロックされている可能性があります）。"
        echo "  次で解錠してからやり直してください:"
        echo "    security unlock-keychain ~/Library/Keychains/login.keychain-db"
    } >&2
    exit 1
fi

# --- 2. the tag's commit and the draft ---------------------------------------------------------

# The tag name alone does not pin the build: bind everything that follows to one commit, the same here and on GitHub.
TAG_COMMIT="$(git -C "$REPO_ROOT" rev-parse --verify --quiet "refs/tags/${TAG}^{commit}")" \
    || die "手元のリポジトリにタグ $TAG がありません。git fetch --tags の後にやり直してください"
[[ "$TAG_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "タグ $TAG のコミット（${TAG_COMMIT}）が SHA-1 の形ではありません"

# Prints the commit a tag on GitHub points to, following annotated tag objects (read-only GETs).
remote_tag_commit() {
    local ref type sha depth
    ref="$(gh api "repos/${REPO}/git/ref/tags/${TAG}" --jq '.object.type + " " + .object.sha')" || return 1
    for depth in 1 2 3 4 5; do
        type="${ref% *}"
        sha="${ref#* }"
        [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
        case "$type" in
            commit) echo "$sha"; return 0 ;;
            tag) ref="$(gh api "repos/${REPO}/git/tags/${sha}" --jq '.object.type + " " + .object.sha')" || return 1 ;;
            *) return 1 ;;
        esac
    done
    return 1
}
remote_commit="$(remote_tag_commit)" || die "GitHub のタグ $TAG のコミットを読めませんでした（タグが push されていない可能性）"
[[ "$remote_commit" == "$TAG_COMMIT" ]] \
    || die "タグ $TAG のコミットが手元（${TAG_COMMIT}）と GitHub（${remote_commit}）で違います。手元のタグを GitHub に合わせて上書きしないでください（それではタグが動かされていても通ってしまいます）。どちらが正しいかを先に調べてください: git rev-parse ${TAG}^{commit} の値と、GitHub のタグのコミット・その release.yml の実行が使ったコミットを比べ、正しくない方のタグを意図して消して作り直してからやり直してください"
log "タグ $TAG のコミット ${TAG_COMMIT}（手元と GitHub で一致）"


# Requires exactly one release for this tag, a draft, and sets DRAFT_ID to its numeric id.
require_single_draft() {
    local rows id draft drafts=0 published=0 found=""
    rows="$(gh api "repos/${REPO}/releases" --paginate --jq ".[] | select(.tag_name == \"${TAG}\") | \"\(.id) \(.draft)\"")" \
        || die "リリースの一覧を取れませんでした"
    while read -r id draft; do
        [[ -n "$id" ]] || continue
        [[ "$id" =~ ^[0-9]+$ ]] || die "リリースの id（${id}）が数字ではありません"
        case "$draft" in
            true) drafts=$((drafts + 1)); found="$id" ;;
            false) published=$((published + 1)) ;;
            *) die "リリース ${id} の draft の値（${draft}）を読めません" ;;
        esac
    done <<<"$rows"
    [[ "$published" == 0 ]] || die "$TAG は公開済みのリリースがあります（${published} 件）"
    [[ "$drafts" == 1 ]] \
        || die "$TAG の下書きがちょうど 1 つではありません（${drafts} 件）。ワークフローの再実行で重複した下書きは GitHub の画面で整理してください"
    DRAFT_ID="$found"
}

# Checks one release read with `gh api` (JSON in $1): its id, tag, draft state, exactly these asset names,
# and the digest GitHub reports for the zip: "sha256:<hex>" requires it, "?sha256:<hex>" compares it only
# when GitHub reports one, "-" skips it. Prints the reasons and returns 1 on any mismatch.
#   check_release <json> <id> <tag> <true|false> <zip name> <[?]sha256:hex|-> <asset name>...
check_release() {
    python3 -I - "$@" <<'PY'
import json, sys
path, want_id, want_tag, want_draft, zip_name, want_digest, *names = sys.argv[1:]
try:
    r = json.load(open(path, encoding="utf-8"))
except ValueError as e:
    sys.exit(f"リリースの JSON を読めません: {e}")
errs = []
if str(r.get("id")) != want_id:
    errs.append(f"id が {r.get('id')}（期待 {want_id}）")
if r.get("tag_name") != want_tag:
    errs.append(f"タグが {r.get('tag_name')}（期待 {want_tag}）")
if r.get("draft") is not (want_draft == "true"):
    errs.append(f"draft が {r.get('draft')}（期待 {want_draft}）")
assets = r.get("assets") or []
got = sorted(str(a.get("name")) for a in assets)
if got != sorted(names):
    errs.append(f"添付が {', '.join(got) or 'なし'}（期待 {', '.join(sorted(names))} だけ）")
optional = want_digest.startswith("?")
want_digest = want_digest.lstrip("?")
if want_digest != "-":
    zips = [a for a in assets if a.get("name") == zip_name]
    digest = zips[0].get("digest") if len(zips) == 1 else None
    if not digest and optional:
        pass
    elif not digest:
        errs.append(f"{zip_name} の digest を API が返しません（照合できないので止めます）")
    elif digest != want_digest:
        errs.append(f"{zip_name} の digest が {digest}（照合した zip は {want_digest}）")
if errs:
    print("; ".join(errs), file=sys.stderr)
    sys.exit(1)
PY
}

require_single_draft
FIRST_DRAFT_ID="$DRAFT_ID"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/stacknest-publish-${TAG}.XXXXXX")"
log "作業の場所: $WORK （消さずに残します）"
mkdir "$WORK/dl" "$WORK/app" "$WORK/archives"

# The draft must carry only what CI attached: the zip and its checksum (an appcast.xml is added below, stable only).
gh api "repos/${REPO}/releases/${DRAFT_ID}" > "$WORK/draft.json" || die "$TAG の下書き（id ${DRAFT_ID}）を読めませんでした"
check_release "$WORK/draft.json" "$DRAFT_ID" "$TAG" true "$ZIP" - "$ZIP" "$SHA" \
    || die "$TAG の下書き（id ${DRAFT_ID}）の中身が想定（$ZIP と $SHA の 2 つだけ）と違います。前の実行で appcast.xml を添付したまま止まったときは、GitHub の画面で下書きから appcast.xml を外してからやり直してください。それ以外の添付は、誰が付けたかを確かめてください"
log "下書き（id ${DRAFT_ID}）の添付は $ZIP と $SHA だけ"

(cd "$WORK/dl" && gh release download "$TAG" --repo "$REPO" --pattern "$ZIP" --pattern "$SHA" --dir .) \
    || die "下書きから $ZIP と $SHA を取れませんでした"
[[ -f "$WORK/dl/$ZIP" && -f "$WORK/dl/$SHA" ]] || die "下書きに $ZIP か $SHA がありません"

# --- 3. verification ---------------------------------------------------------------------------

# read returns 1 at EOF when the file has no trailing newline (printf '%s  %s'); go on if it read a value.
read -r want_hash want_name _rest < "$WORK/dl/$SHA" || [[ -n "${want_hash:-}" ]] || die "$SHA を読めません"
want_name="${want_name#\*}"
[[ "$want_name" == "$ZIP" ]] || die "$SHA が別のファイル（${want_name}）を指しています"
[[ "$want_hash" =~ ^[0-9a-f]{64}$ ]] || die "$SHA の値が sha256 の形ではありません"
got_hash="$(shasum -a 256 "$WORK/dl/$ZIP" | awk '{print $1}')"
[[ "$got_hash" == "$want_hash" ]] || die "sha256 が一致しません（CI: $want_hash / 取得: ${got_hash}）"
log "sha256 一致"

gh attestation verify "$WORK/dl/$ZIP" \
    --repo "$REPO" \
    --signer-workflow "${REPO}/.github/workflows/release.yml" \
    --source-ref "refs/tags/${TAG}" \
    --source-digest "$TAG_COMMIT" \
    --deny-self-hosted-runners >/dev/null \
    || die "attestation の照合に失敗しました（このワークフロー・このタグのビルドの zip ではない可能性）"
log "attestation 一致（${REPO} の release.yml・refs/tags/${TAG}・${TAG_COMMIT}）"

ditto -x -k "$WORK/dl/$ZIP" "$WORK/app" || die "$ZIP を展開できません"
APP="$WORK/app/StackNest.app"
[[ -d "$APP" ]] || die "$ZIP に StackNest.app がありません"
"$CHECK_APP" "$APP" || die "check-release-app.sh が配布物を拒みました（署名者・Hardened Runtime・Sparkle のキー・Universal など）"

short="$("$PLISTBUDDY" -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")" \
    || die "CFBundleShortVersionString を読めません"
build="$("$PLISTBUDDY" -c "Print :CFBundleVersion" "$APP/Contents/Info.plist")" \
    || die "CFBundleVersion を読めません"
[[ "$short" == "$VERSION" ]] || die "CFBundleShortVersionString（${short}）がタグ（${VERSION}）と違います"
[[ "$build" =~ ^[0-9]+$ ]] || die "CFBundleVersion（${build}）が整数ではありません"

# Read an appcast and print key=value lines (items, max_version, top_*, signed, script).
# The feed is downloaded data: parse it with the stdlib XML parser in isolated mode.
appcast_info() {
    python3 -I - "$1" <<'PY'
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
out = [("items", str(len(items))),
       ("max_version", str(max((int(v) for v in vs), default=0)) if all(v.isdigit() for v in vs) else "invalid")]
if items:
    top = items[0]
    enc = top.find("enclosure")
    out += [("top_version", vs[0]),
            ("top_short", (top.findtext(SP + "shortVersionString") or "").strip()),
            ("top_url", enc.get("url", "") if enc is not None else ""),
            ("top_length", enc.get("length", "") if enc is not None else ""),
            ("top_ed", "yes" if enc is not None and enc.get(SP + "edSignature") else "no")]
signed = re.search(r"<!-- sparkle-signatures:\s*\nedSignature: \S+", text) is not None
# Active content: a script element, or a link/source that is not plain https (javascript:, data:, ...).
links = re.findall(r"""(?:href|src)\s*=\s*["']([^"']*)""", text, re.I)
script = re.search(r"<script", text, re.I) is not None or any(not l.startswith("https://") for l in links)
out += [("signed", "yes" if signed else "no"), ("script", "yes" if script else "no")]
# One line per value: a line break inside a value (e.g. "&#10;") would add a forged key=value line.
for k, v in out:
    if "\n" in v or "\r" in v:
        sys.exit(f"a line break in {k} of the feed")
for k, v in out:
    print(f"{k}={v}")
PY
}

# Load appcast_info output into AC_<key> variables. Every known key is reset first (nothing is left over
# from an earlier feed; empty, not unset, because of set -u), and only the known keys are accepted.
AC_KEYS=(items max_version top_version top_short top_url top_length top_ed signed script)
load_appcast() {
    local out k v
    for k in "${AC_KEYS[@]}"; do
        printf -v "AC_$k" '%s' ""
    done
    out="$(appcast_info "$1")" || die "$2 を XML として読めません（または値に改行があります）"
    while IFS='=' read -r k v; do
        case "$k" in
            items|max_version|top_version|top_short|top_url|top_length|top_ed|signed|script) ;;
            *) die "$2 の読み取りに知らない項目（${k}）があります" ;;
        esac
        printf -v "AC_$k" '%s' "$v"
    done <<<"$out"
}

PREV="$WORK/prev-appcast.xml"
HAVE_PREV=0
code="$(curl -sSL --proto '=https' --proto-redir '=https' --retry 2 -o "$PREV" -w '%{http_code}' "$FEED_URL")" \
    || die "今の appcast（${FEED_URL}）を取れませんでした（ネットワーク）。履歴を落とさないため止めます"
case "$code" in
    200)
        HAVE_PREV=1
        load_appcast "$PREV" "今の appcast"
        [[ "$AC_max_version" =~ ^[0-9]+$ ]] || die "今の appcast の sparkle:version が整数ではありません"
        prev_items="$AC_items"
        # 10#: a leading zero ("010") must not make the number octal (nor "08" a bash error).
        (( 10#$build > 10#$AC_max_version )) \
            || die "CFBundleVersion（${build}）が今の appcast の最新（${AC_max_version}）より大きくありません。Info.plist と project.yml の CFBundleVersion を上げ、新しい版のタグで出し直してください（タグは作り直せません）"
        log "CFBundleVersion $build > 公開中の $AC_max_version"
        ;;
    404)
        # Only the first Sparkle release (and its prereleases) may start without a feed, and only when no
        # published release has ever carried an appcast.xml. Otherwise the signed history was lost: stop.
        [[ "${VERSION%%-*}" == "$SPARKLE_FIRST_VERSION" ]] \
            || die "$FEED_URL が 404 です（公開中の appcast がありません）。$SPARKLE_FIRST_VERSION の後の版を履歴なしで出すと、これまでの署名済みの履歴が落ちます。前の安定版を Latest に戻すか、その appcast.xml を添付し直して署名済みのフィードの履歴を戻してからやり直してください"
        published_assets="$(gh api "repos/${REPO}/releases" --paginate --jq '.[] | select(.draft == false) | .assets[].name')" \
            || die "リリースの一覧を取れませんでした"
        if grep -qx 'appcast.xml' <<<"$published_assets"; then
            die "公開済みのリリースに appcast.xml があるのに $FEED_URL が 404 です。署名済みのフィードの履歴を戻して（そのリリースを Latest に戻すなど）からやり直してください"
        fi
        prev_items=0
        log "公開中の appcast はまだありません（Sparkle の最初のリリース）。履歴なしで作ります"
        ;;
    *)
        die "今の appcast の取得が HTTP $code でした。履歴を落とさないため止めます"
        ;;
esac

# --- 4. appcast (stable only) ------------------------------------------------------------------

LOCAL_APPCAST="$WORK/archives/appcast.xml"
if (( PRERELEASE == 0 )); then
    SPARKLE_BIN="$("$FETCH_TOOLS")" || die "Sparkle のツールを用意できません"

    # Release notes: this version's section of CHANGELOG.md (Japanese) and CHANGELOG.en.md (English), read at the
    # tag's commit (not the tag name, which could be moved after the checks above).
    for cl in CHANGELOG.md CHANGELOG.en.md; do
        gh api "repos/${REPO}/contents/${cl}?ref=${TAG_COMMIT}" -H "Accept: application/vnd.github.raw" \
            > "$WORK/$cl" || die "タグ $TAG のコミット $TAG_COMMIT の $cl を取れませんでした"
        # Same extraction as release.yml's "Compose release notes".
        awk -v v="$VERSION" '
          index($0, "## [" v "]") == 1 { sub(/^## /, "### "); print; inside = 1; next }
          inside && /^## / { exit }
          inside && /^\[[^]]+\]: / { next }
          inside { print }
        ' "$WORK/$cl" > "$WORK/section-$cl"
        [[ -s "$WORK/section-$cl" ]] || die "$cl に $VERSION の節がありません（リリースのコミットには日英の両方の節が要ります）"
    done

    # Static HTML fragment (no DOCTYPE/body, no script): escaped text, a small Markdown subset, https links only.
    # Japanese first, then English.
    python3 -I - "$TAG" "$WORK/section-CHANGELOG.md" "$WORK/section-CHANGELOG.en.md" \
        > "$WORK/archives/StackNest-${TAG}.html" <<'PY'
import html, re, sys
tag = sys.argv[1]

def inline(s):
    out, pos = [], 0
    token = re.compile(r"`([^`]+)`|\*\*(.+?)\*\*|\[([^\]]+)\]\(([^)\s]+)\)")
    for m in token.finditer(s):
        out.append(html.escape(s[pos:m.start()]))
        if m.group(1) is not None:
            out.append(f"<code>{html.escape(m.group(1))}</code>")
        elif m.group(2) is not None:
            out.append(f"<strong>{inline(m.group(2))}</strong>")
        else:
            text, url = m.group(3), m.group(4)
            if url.startswith("https://"):
                out.append(f'<a href="{html.escape(url, quote=True)}">{inline(text)}</a>')
            else:
                out.append(inline(text))
        pos = m.end()
    out.append(html.escape(s[pos:]))
    return "".join(out)

out, para, quote, stack = [], [], [], []   # stack: list depths with an open <li>

def close_para():
    if para:
        out.append("<p>" + " ".join(inline(p) for p in para) + "</p>")
        para.clear()

def close_quote():
    if quote:
        out.append("<blockquote><p>" + " ".join(inline(q) for q in quote) + "</p></blockquote>")
        quote.clear()

def close_lists(to=0):
    while len(stack) > to:
        stack.pop()
        out.append("</li></ul>")

def close_all():
    close_para(); close_quote(); close_lists()

def render(lines):
  for raw in lines:
    line = raw.rstrip()
    if not line.strip():
        close_all(); continue
    h = re.match(r"^(#{2,6})\s+(.*)$", line)
    if h:
        close_all()
        level = len(h.group(1))
        out.append(f"<h{level}>{inline(h.group(2))}</h{level}>"); continue
    q = re.match(r"^>\s?(.*)$", line)
    if q:
        close_para(); close_lists(); quote.append(q.group(1)); continue
    li = re.match(r"^(\s*)[-*]\s+(.*)$", line)
    if li:
        close_para(); close_quote()
        depth = len(li.group(1)) // 2 + 1
        if depth > len(stack) + 1:
            depth = len(stack) + 1
        if depth <= len(stack):
            close_lists(depth)
            out.append("</li><li>" + inline(li.group(2)))
        else:
            out.append("<ul><li>" + inline(li.group(2)))
            stack.append(depth)
        continue
    if stack and raw.startswith(" "):
        out.append("<br>" + inline(line.strip())); continue
    close_lists(); close_quote(); para.append(line.strip())
  close_all()

repo = "https://github.com/shelfsmith/stacknest"
page = f"{repo}/releases/tag/{html.escape(tag)}"
ja_path, en_path = sys.argv[2], sys.argv[3]
render(open(ja_path, encoding="utf-8").read().splitlines())
out.append(f'<p>全文は <a href="{repo}/blob/main/CHANGELOG.md">CHANGELOG.md</a> と '
           f'<a href="{page}">リリースのページ</a>にあります。</p>')
out.append("<hr>")
render(open(en_path, encoding="utf-8").read().splitlines())
out.append(f'<p>See <a href="{repo}/blob/main/CHANGELOG.en.md">CHANGELOG.en.md</a> and '
           f'<a href="{page}">the release page</a> for the full history.</p>')
print("\n".join(out))
PY
    [[ -s "$WORK/archives/StackNest-${TAG}.html" ]] || die "リリースノートの HTML を作れませんでした"

    cp "$WORK/dl/$ZIP" "$WORK/archives/$ZIP"
    (( HAVE_PREV == 0 )) || cp "$PREV" "$LOCAL_APPCAST"

    echo "publish-release: これからキーチェーンの鍵（アカウント ${KEY_ACCOUNT}）を使います（公開鍵の照合・前の appcast の署名の確かめ・generate_appcast の署名・作った appcast の確かめ）。" >&2
    echo "publish-release: キーチェーンの許可のダイアログが出たら、そのたびに「許可」（Allow）を選んでください。「常に許可」（Always Allow）は選ばないでください。" >&2

    # generate_appcast only warns when the keychain key differs from the app's SUPublicEDKey; a feed signed with
    # another key would be rejected by every installed copy (SURequireSignedFeed). check-release-app.sh has already
    # proved the app carries sparkle-public-key.txt, so compare the keychain's public key with that file.
    want_pub="$(tr -d '[:space:]' < "$SCRIPT_DIR/sparkle-public-key.txt")"
    have_pub="$("$SPARKLE_BIN/generate_keys" --account "$KEY_ACCOUNT" -p)" \
        || die "キーチェーンにアカウント ${KEY_ACCOUNT} の Sparkle の鍵が見つかりません"
    have_pub="$(tr -d '[:space:]' <<<"$have_pub")"
    [[ -n "$want_pub" && "$have_pub" == "$want_pub" ]] \
        || die "キーチェーンの鍵（アカウント ${KEY_ACCOUNT}）の公開鍵が Scripts/release/sparkle-public-key.txt と違います（キーチェーン: ${have_pub:-なし}）。この鍵で署名すると、入っている版はすべて appcast を拒みます"
    log "キーチェーンの公開鍵が sparkle-public-key.txt と一致"

    if (( HAVE_PREV == 1 )); then
        "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$PREV" \
            || die "公開中の appcast の署名がこの鍵で確かめられません。履歴として使わずに止めます"
        log "公開中の appcast の署名を確かめました"
    fi

    "$SPARKLE_BIN/generate_appcast" \
        --account "$KEY_ACCOUNT" \
        --download-url-prefix "https://github.com/${REPO}/releases/download/${TAG}/" \
        --embed-release-notes \
        --full-release-notes-url "https://github.com/${REPO}/releases/tag/${TAG}" \
        --link "$SITE_URL" \
        --maximum-versions 0 \
        "$WORK/archives" || die "generate_appcast が失敗しました"

    # Check what will be uploaded; the file is signed, so it is never edited after this point.
    [[ -f "$LOCAL_APPCAST" ]] || die "appcast.xml ができていません"
    zip_len="$(stat -f %z "$WORK/dl/$ZIP")"
    load_appcast "$LOCAL_APPCAST" "作った appcast"
    [[ "$AC_items" == "$((prev_items + 1))" ]] || die "作った appcast の項目が ${AC_items} 件です（期待 $((prev_items + 1)) 件。履歴が落ちた可能性）"
    [[ "$AC_top_version" == "$build" ]] || die "作った appcast の先頭の sparkle:version（${AC_top_version}）が $build ではありません"
    [[ "$AC_top_short" == "$VERSION" ]] || die "作った appcast の先頭の版（${AC_top_short}）が $VERSION ではありません"
    [[ "$AC_top_url" == "https://github.com/${REPO}/releases/download/${TAG}/${ZIP}" ]] \
        || die "作った appcast の zip の URL が違います: $AC_top_url"
    [[ "$AC_top_length" == "$zip_len" ]] || die "作った appcast の長さ（${AC_top_length}）が zip（${zip_len}）と違います"
    [[ "$AC_top_ed" == yes ]] || die "作った appcast の zip に EdDSA の署名がありません"
    [[ "$AC_signed" == yes ]] || die "作った appcast に署名（sparkle-signatures）がありません"
    [[ "$AC_script" == no ]] || die "作った appcast に script か https 以外のリンクがあります"
    "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$LOCAL_APPCAST" \
        || die "作った appcast の署名がキーチェーンの鍵で確かめられません（まだ何も添付していません）"
    log "appcast を確かめました（$AC_items 件・先頭 $VERSION ($build)・長さ ${zip_len}）"

    (cd "$WORK/archives" && "$GUARD" release upload "$TAG" appcast.xml --repo "$REPO" --clobber) \
        || die "appcast.xml を下書きに添付できませんでした（まだ公開していません）"
    log "appcast.xml を下書きに添付しました"
fi

# --- 5. publish --------------------------------------------------------------------------------

# After a stable run attached appcast.xml, a re-run refuses the draft until it is removed (see the draft check).
RERUN_HINT=""
if (( PRERELEASE == 0 )); then
    RERUN_HINT="（下書きには appcast.xml が添付済みです。やり直す前に、GitHub の画面で下書きから appcast.xml を外してください）"
fi

# The same draft as the one checked above, still carrying only the expected assets.
require_single_draft
[[ "$DRAFT_ID" == "$FIRST_DRAFT_ID" ]] \
    || die "$TAG の下書きの id が変わりました（${FIRST_DRAFT_ID} → ${DRAFT_ID}）。照合した下書きではないので公開しません${RERUN_HINT}"
WANT_ASSETS=("$ZIP" "$SHA")
if (( PRERELEASE == 0 )); then
    WANT_ASSETS+=(appcast.xml)
fi
gh api "repos/${REPO}/releases/${DRAFT_ID}" > "$WORK/draft-before-publish.json" \
    || die "$TAG の下書き（id ${DRAFT_ID}）を読めませんでした${RERUN_HINT}"
# The zip's digest is compared here only when GitHub reports one for the draft asset: whether drafts carry a
# digest is not guaranteed, and the check after publishing requires it (fails closed) in any case. A digest
# that differs from the verified sha256 means the zip was replaced after it was checked: do not publish.
check_release "$WORK/draft-before-publish.json" "$DRAFT_ID" "$TAG" true "$ZIP" "?sha256:${got_hash}" "${WANT_ASSETS[@]}" \
    || die "公開の直前の下書き（id ${DRAFT_ID}）が照合したもの（${WANT_ASSETS[*]}・$ZIP の sha256 ${got_hash}）と違います。公開しません${RERUN_HINT}"
if (( PRERELEASE == 0 )); then
    (cd "$WORK" && "$GUARD" release edit "$TAG" --repo "$REPO" --draft=false --latest) \
        || die "公開に失敗しました（下書きのまま）${RERUN_HINT}"
else
    (cd "$WORK" && "$GUARD" release edit "$TAG" --repo "$REPO" --draft=false --prerelease --latest=false) \
        || die "公開に失敗しました（下書きのまま）"
fi
log "$TAG を公開しました"

# --- 6. after publishing -----------------------------------------------------------------------

published_fail() {
    {
        echo "publish-release: 失敗: $*"
        echo "  $TAG はすでに公開済みです。次を確かめてください:"
        echo "  - https://github.com/${REPO}/releases/tag/${TAG} の添付が ${WANT_ASSETS[*]} だけで、$ZIP の sha256 が ${got_hash} か"
        if (( PRERELEASE == 0 )); then
            echo "  - https://github.com/${REPO}/releases/tag/${TAG} の appcast.xml が作業の場所のもの（${LOCAL_APPCAST}）と同じか"
            echo "  - 添付が違う・無いときは、一つ前の安定版を Latest に戻す（$GUARD release edit <前のタグ> --repo $REPO --latest）。"
            echo "    利用者のフィードは前の appcast に戻ります"
        else
            echo "  - 添付が違うときは、リリースのページに注意を書き、利用者に入れないよう知らせる"
        fi
        echo "  公開したリリースは immutable releases により下書きにも戻せず、添付も変えられません。直すには版を上げて出し直す"
    } >&2
    exit 1
}

# The published release is the draft that was checked: same id and tag, only the expected assets, and the
# zip GitHub serves has the sha256 verified above (GitHub's asset digest; no digest means it cannot be checked).
# Read by tag (only a published release is served there), retrying: right after publishing it may not be served yet.
read_ok=0
for attempt in 1 2 3 4 5; do
    if gh api "repos/${REPO}/releases/tags/${TAG}" > "$WORK/published.json"; then
        read_ok=1
        break
    fi
    log "公開した $TAG をまだ読めません（$attempt 回目）。待ってから読み直します"
    sleep 5
done
(( read_ok == 1 )) || published_fail "公開した $TAG を読めません（5 回）。照合はできていません"
check_release "$WORK/published.json" "$DRAFT_ID" "$TAG" false "$ZIP" "sha256:${got_hash}" "${WANT_ASSETS[@]}" \
    || published_fail "公開した $TAG が照合したもの（下書き id ${DRAFT_ID}・${WANT_ASSETS[*]}・$ZIP の digest sha256:${got_hash}）と違います（理由は上の行）"
log "公開した $TAG は照合した下書き（id ${DRAFT_ID}）で、$ZIP の digest も一致"

if (( PRERELEASE == 1 )); then
    latest="$(gh api "repos/${REPO}/releases/latest" --jq .tag_name)" || published_fail "最新のリリースを読めません"
    [[ "$latest" != "$TAG" ]] || published_fail "プレリリースが Latest になっています（フィードが 404 になります）"
    log "完了（プレリリース・appcast なし・Latest は $latest のまま）"
    exit 0
fi

PUBLISHED="$WORK/published-appcast.xml"
# GitHub keeps redirecting releases/latest/download to the previous release for a few minutes after a
# publish (2026-12-06, 0.18.0: about 5 minutes). Wait up to 20 x 30 s before calling it a failure.
ok=0
for attempt in $(seq 1 20); do
    pcode="$(curl -sSL --proto '=https' --proto-redir '=https' --retry 2 -o "$PUBLISHED" -w '%{http_code}' "$FEED_URL")" || pcode="error"
    if [[ "$pcode" == 200 ]] && cmp -s "$PUBLISHED" "$LOCAL_APPCAST"; then
        ok=1
        break
    fi
    (( attempt == 1 )) && log "GitHub は公開の後しばらく releases/latest の転送先を前のリリースのままにします。最長 10 分待ちます"
    log "公開後の appcast がまだ一致しません（HTTP ${pcode}・$attempt 回目）。30 秒待って取り直します"
    sleep 30
done
(( ok == 1 )) || published_fail "$FEED_URL が添付した appcast.xml と一致しません"
load_appcast "$PUBLISHED" "公開後の appcast"
[[ "$AC_top_version" == "$build" && "$AC_top_short" == "$VERSION" \
   && "$AC_top_url" == "https://github.com/${REPO}/releases/download/${TAG}/${ZIP}" \
   && "$AC_top_length" == "$zip_len" && "$AC_signed" == yes ]] \
    || published_fail "公開後の appcast の先頭の項目が期待と違います"
log "完了: $FEED_URL の先頭は $VERSION ($build)・${ZIP}（$zip_len バイト）・署名あり"
