#!/usr/bin/env python3
"""更新の画面に出す説明（静的な HTML の断片）を、CHANGELOG の節から作って標準出力へ出す。

  python3 -I Scripts/release/release-notes.py <tag> <build> <ja-section> <en-section> [<build> <ja> <en> ...]

  <tag>         リリースのタグ（「リリースのページ」のリンクに使う）
  <build>       その版の CFBundleVersion（数字だけ）
  <ja-section>  その版の CHANGELOG.md の節だけを入れたファイル（<en-section> は CHANGELOG.en.md）

版は新しい順に渡す。日本語の囲みに全部の版、<hr>、英語の囲みに同じ順で並べる。

Sparkle は入れる版の説明だけを出すが、説明の中の data-sparkle-version が入っている版の CFBundleVersion と同じ
要素に sparkle-installed-version のクラスを付ける。それを使い、入っている版とそれより古い版の節を CSS で隠す。
合う版が無いときは全部出る。

引数が違う・節が空・ファイルが読めないときは、何も出力せずに 0 以外で終わる。
使う側: publish-release.sh と make-update-smoke-builds.sh。標準ライブラリだけで動く。
"""

import html
import re
import sys

STYLE = "<style>.sparkle-installed-version, .sparkle-installed-version ~ section { display: none }</style>"
REPO = "https://github.com/shelfsmith/stacknest"


def fail(message):
    print(f"release-notes: {message}", file=sys.stderr)
    sys.exit(1)


# A small Markdown subset: the text is escaped, and only https links become links.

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


def read_section(path):
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except (OSError, UnicodeDecodeError) as e:
        fail(f"cannot read a section: {e}")
    if not text.strip():
        fail(f"empty section: {path}")
    return text.splitlines()


def main(args):
    if len(args) < 4 or len(args) % 3 != 1:
        fail("usage: release-notes.py <tag> <build> <ja-section> <en-section> [<build> <ja> <en> ...]")
    tag = args[0]
    versions = []
    for i in range(1, len(args), 3):
        build, ja, en = args[i:i + 3]
        if not re.fullmatch(r"[0-9]+", build):
            fail(f"the build number is not a number: {build!r}")
        versions.append((build, read_section(ja), read_section(en)))

    page = f"{REPO}/releases/tag/{html.escape(tag)}"
    links = (f'<p>全文は <a href="{REPO}/blob/main/CHANGELOG.md">CHANGELOG.md</a> と '
             f'<a href="{page}">リリースのページ</a>にあります。</p>',
             f'<p>See <a href="{REPO}/blob/main/CHANGELOG.en.md">CHANGELOG.en.md</a> and '
             f'<a href="{page}">the release page</a> for the full history.</p>')
    out.append(STYLE)
    for language, link in enumerate(links):
        if language > 0:
            out.append("<hr>")
        out.append("<div>")
        for build, *sections in versions:
            out.append(f'<section data-sparkle-version="{build}">')
            render(sections[language])
            out.append("</section>")
        out.append(link)       # outside the sections: shown whatever is installed
        out.append("</div>")
    sys.stdout.reconfigure(encoding="utf-8")
    print("\n".join(out))


if __name__ == "__main__":
    main(sys.argv[1:])
