// SPDX-License-Identifier: MIT
// epub-sanitize.js（EPUB の章の中身の掃除と外部リンクの判定）を確かめる。
// Node には DOMParser が無いので、sanitizeMarkup の DOM の部分（parse・serialize）を
// この下の最小の XML 木（要素・属性・テキスト）に差し替えて試す。実物の DOMParser の道はブラウザで確かめる。
import { test } from "node:test";
import assert from "node:assert/strict";

const {
    normalizeMediaType, isPassthroughType, sanitizeMarkup, installSanitizer, externalLinkTarget,
} = await import("../Sources/LibraryServer/Resources/web/epub-sanitize.js");

// ---- 最小の DOM 木（DOMParser・XMLSerializer の代わり） -----------------------

class Attr {
    constructor(name, value) {
        this.name = name;
        this.localName = name.includes(":") ? name.slice(name.indexOf(":") + 1) : name;
        this.value = value;
    }
}

class Node {
    constructor(nodeType) { this.nodeType = nodeType; this.parentNode = null; this.childNodes = []; }
    get children() { return this.childNodes.filter((n) => n.nodeType === 1); }
    append(n) { n.parentNode = this; this.childNodes.push(n); }
    removeChild(n) {
        const i = this.childNodes.indexOf(n);
        if (i < 0) throw new Error("not a child");
        this.childNodes.splice(i, 1);
        n.parentNode = null;
        return n;
    }
}

class Element extends Node {
    constructor(tagName) {
        super(1);
        this.tagName = tagName;
        // DOMParser（XML）と同じく、接頭辞を除いた名前が localName。
        this.localName = tagName.includes(":") ? tagName.slice(tagName.indexOf(":") + 1) : tagName;
        this._attrs = [];
        // DOM と同じく template の中身は children ではなく content（DocumentFragment）に入る。
        if (this.localName === "template") { this.content = new Node(11); this.content.host = this; }
    }
    get attributes() { return this._attrs.slice(); }
    getAttribute(name) { return this._attrs.find((a) => a.name === name)?.value ?? null; }
    removeAttributeNode(attr) {
        const i = this._attrs.indexOf(attr);
        if (i < 0) throw new Error("not an attribute of this element");
        this._attrs.splice(i, 1);
        return attr;
    }
    remove() { this.parentNode?.removeChild(this); }
}

class Text extends Node { constructor(raw) { super(3); this.raw = raw; } }
// <!--…-->（8）・<?…?>（7）・<!…>（10）を元の文字列のまま持つ。
class Raw extends Node { constructor(raw, nodeType) { super(nodeType); this.raw = raw; } }

const decodeEntities = (v) => v
    .replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCodePoint(parseInt(h, 16)))
    .replace(/&#(\d+);/g, (_, d) => String.fromCodePoint(Number(d)))
    .replace(/&(lt|gt|quot|apos|amp);/g, (_, n) => ({ lt: "<", gt: ">", quot: '"', apos: "'", amp: "&" })[n]);
const escapeAttr = (v) => v.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

class Doc extends Node {
    constructor() { super(9); }
    get documentElement() { return this.children[0] ?? null; }
}

/// XML の型では整形式だけを読み、閉じタグの食い違い・閉じ忘れは DOMParser と同じく parsererror 要素を入れる。
/// text/html では失敗しない（食い違う閉じタグは開いている祖先まで閉じるか無視し、閉じ忘れは最後に閉じ、
/// <?…?> はコメントにし、根の要素が無ければ html で包む）。DTD の実体は扱わない。
function stubParse(text, type = "application/xml") {
    if (type === "text/html") return stubParseHTML(text);
    const doc = new Doc();
    let cur = doc;
    let error = false;
    const re = /<!--[\s\S]*?-->|<\?[\s\S]*?\?>|<![^>]*>|<\/([^\s>]+)\s*>|<([^\s/>!?]+)((?:\s+[^\s=/>]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(\/?)>|[^<]+|</g;
    let m;
    while ((m = re.exec(text)) !== null) {
        const [tok, endName, startName, attrText, selfClose] = m;
        if (endName !== undefined) {
            const open = cur.nodeType === 11 ? cur.host : cur;
            if (open?.nodeType !== 1 || open.tagName !== endName) { error = true; break; }
            cur = open.parentNode;
        } else if (startName !== undefined) {
            const el = new Element(startName);
            for (const a of attrText.matchAll(/([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)) {
                el._attrs.push(new Attr(a[1], decodeEntities(a[2] ?? a[3])));
            }
            cur.append(el);
            if (!selfClose) cur = el.content ?? el;
        } else if (tok === "<") {
            error = true; break;
        } else if (tok.startsWith("<")) {
            cur.append(new Raw(tok, tok.startsWith("<!--") ? 8 : tok.startsWith("<?") ? 7 : 10));
        } else {
            cur.append(new Text(tok));
        }
    }
    if (cur !== doc || doc.children.length !== 1) error = true;
    if (error) {
        const errDoc = new Doc();
        const root = new Element("html");
        errDoc.append(root);
        root.append(new Element("parsererror"));
        return errDoc;
    }
    return doc;
}

function stubParseHTML(text) {
    const doc = new Doc();
    const root = new Element("html");
    let cur = root;
    const re = /<!--[\s\S]*?-->|<\?[\s\S]*?\?>|<![^>]*>|<\/([^\s>]+)\s*>|<([^\s/>!?]+)((?:\s+[^\s=/>]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(\/?)>|[^<]+|</g;
    let m;
    let sawRoot = false;
    while ((m = re.exec(text)) !== null) {
        const [tok, endName, startName, attrText, selfClose] = m;
        if (endName !== undefined) {
            let open = cur;
            while (open && open !== root) {
                const el = open.nodeType === 11 ? open.host : open;
                if (el.tagName === endName) { cur = el.parentNode; break; }
                open = el.parentNode;
            }
        } else if (startName !== undefined) {
            if (startName === "html" && !sawRoot) { sawRoot = true; continue; }
            const el = new Element(startName);
            for (const a of attrText.matchAll(/([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)) {
                el._attrs.push(new Attr(a[1], decodeEntities(a[2] ?? a[3])));
            }
            cur.append(el);
            if (!selfClose) cur = el.content ?? el;
        } else if (tok === "<") {
            cur.append(new Text(tok));
        } else if (tok.startsWith("<!--") || tok.startsWith("<?")) {
            cur.append(new Raw(tok.startsWith("<?") ? `<!--${tok.slice(1, -1)}-->` : tok, 8));
        } else if (tok.startsWith("<!")) {
            // doctype: dropped
        } else {
            cur.append(new Text(tok));
        }
    }
    doc.append(root);
    return doc;
}

function stubSerialize(node) {
    if (node.nodeType === 9 || node.nodeType === 11) return node.childNodes.map(stubSerialize).join("");
    if (node.nodeType !== 1) return node.raw;
    const attrs = node.attributes.map((a) => ` ${a.name}="${escapeAttr(a.value)}"`).join("");
    const kids = (node.content ?? node).childNodes;
    if (kids.length === 0) return `<${node.tagName}${attrs}/>`;
    return `<${node.tagName}${attrs}>${kids.map(stubSerialize).join("")}</${node.tagName}>`;
}

const parsedTypes = [];
const dom = {
    parse: (text, type) => { parsedTypes.push(type); return stubParse(text, type); },
    serialize: stubSerialize,
};
const clean = (text, type = "application/xhtml+xml") => sanitizeMarkup(text, type, dom);

const XHTML_HEAD = `<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE html>`;
const wrap = (body) =>
    `${XHTML_HEAD}<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>t</title></head><body>${body}</body></html>`;

// ---- normalizeMediaType ------------------------------------------------------

test("normalizeMediaType: 小文字にしてパラメータと前後の空白を落とす", () => {
    assert.equal(normalizeMediaType("Application/XHTML+XML; charset=utf-8"), "application/xhtml+xml");
    assert.equal(normalizeMediaType("  text/CSS  "), "text/css");
    assert.equal(normalizeMediaType(""), "");
    assert.equal(normalizeMediaType(undefined), "");
});

// ---- isPassthroughType -------------------------------------------------------

test("isPassthroughType: CSS・ラスタ画像・フォント・音声・動画はそのまま通す", () => {
    for (const type of ["text/css", "image/png", "image/jpeg", "font/woff2", "application/font-woff",
        "application/vnd.ms-opentype", "application/x-font-ttf", "audio/mpeg", "video/mp4", "Image/PNG"]) {
        assert.equal(isPassthroughType(type), true, type);
    }
});

test("isPassthroughType: 文書・SVG・スクリプト・空の型は通さない", () => {
    for (const type of ["application/xml", "image/svg+xml", "Image/SVG+XML", "text/html",
        "application/xhtml+xml", "application/javascript", ""]) {
        assert.equal(isPassthroughType(type), false, type);
    }
});

// ---- sanitizeMarkup ----------------------------------------------------------

test("sanitizeMarkup: script 要素（SVG の接頭辞付きを含む）を落とす", () => {
    const out = clean(wrap(
        `<p>a</p><script>x()</script><svg:svg xmlns:svg="http://www.w3.org/2000/svg"><svg:script>y()</svg:script><svg:rect width="1"/></svg:svg>`));
    assert.doesNotMatch(out, /script/i);
    assert.match(out, /<p>a<\/p>/);
    assert.match(out, /<svg:rect width="1"\/>/);
});

test("sanitizeMarkup: on で始まる属性を落とす", () => {
    const out = clean(wrap(`<img src="a.png" onload="x()" alt="a"/><p ONERROR="y()" class="c">b</p>`));
    assert.doesNotMatch(out, /onload|onerror/i);
    assert.match(out, /<img src="a.png" alt="a"\/>/);
    assert.match(out, /<p class="c">b<\/p>/);
});

test("sanitizeMarkup: javascript: と data:text/html の URL を持つ属性を落とす", () => {
    const out = clean(wrap(
        `<a href="javascript:x()">1</a><a href=" JavaScript:y()">2</a>`
        + `<iframe src="data:text/html,z"/><form action="javascript:f()"><button formaction="JAVASCRIPT:g()">b</button></form>`
        + `<svg xmlns:xlink="http://www.w3.org/1999/xlink"><a xlink:href="javascript:h()">4</a></svg>`
        + `<a href="Data:Text/HTML;base64,AA">5</a>`));
    assert.doesNotMatch(out, /javascript:/i);
    assert.doesNotMatch(out, /data:text\/html/i);
    assert.match(out, /<a>1<\/a><a>2<\/a>/);
    assert.match(out, /<form><button>b<\/button><\/form>/);
    assert.match(out, /<a>4<\/a>/);
    assert.match(out, /<a>5<\/a>/);
});

test("sanitizeMarkup: 体裁の属性・要素とふつうのリンクを残す", () => {
    const body = `<section epub:type="chapter" xml:lang="ja" class="vrtl" style="writing-mode: vertical-rl">`
        + `<p><ruby>漢<rt>かん</rt></ruby>字</p>`
        + `<a href="ch2.xhtml#p1">次</a><a href="https://example.com/">外</a>`
        + `<img src="images/a.png" alt="a"/></section>`;
    const input = wrap(body).replace("<title>t</title>", `<title>t</title><link rel="stylesheet" type="text/css" href="style.css"/>`);
    const out = clean(input);
    assert.equal(out, input);
});

test("sanitizeMarkup: 名前空間の宣言は接頭辞の名前によらず残す", () => {
    const input = `<package xmlns="http://www.idpf.org/2007/opf" xmlns:onix="urn:x-onix"><onix:item onix:id="1"/></package>`;
    assert.equal(clean(input, "application/xml"), input);
});

test("sanitizeMarkup: スキームの途中の空白文字（文字参照のタブを含む）を無視して落とす", () => {
    const out = clean(wrap(`<a href="java&#9;script:x()">1</a><a href="java&#x0A;script:y()">2</a>`));
    assert.match(out, /<a>1<\/a><a>2<\/a>/);
});

test("sanitizeMarkup: srcdoc 属性を落とす", () => {
    const out = clean(wrap(`<iframe srcdoc="&lt;p&gt;a&lt;/p&gt;" title="t"/>`));
    assert.match(out, /<iframe title="t"\/>/);
});

test("sanitizeMarkup: href・on… を書き換える SVG のアニメーション要素を落とし、ほかは残す", () => {
    const svg = (inner) => `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">${inner}</svg>`;
    const out = clean(svg(
        `<a><animate attributeName="href" to="x"/><set attributeName="xlink:href" to="y"/>`
        + `<animateMotion attributeName="onclick"/><animateTransform attributeName="ONload"/>`
        + `<svg:set attributeName="href"/><text>t</text></a>`
        + `<rect><animate attributeName="width" from="1" to="2"/><set attributeName="fill" to="red"/></rect>`), "image/svg+xml");
    assert.equal(out, svg(`<a><text>t</text></a><rect><animate attributeName="width" from="1" to="2"/><set attributeName="fill" to="red"/></rect>`));
});

test("sanitizeMarkup: template の中身も掃除し、shadowrootmode・shadowroot を落とす", () => {
    const out = clean(`<html><body><template shadowrootmode="open"><script>x()</script><p onclick="y()">a</p></template>`
        + `<template shadowroot="closed"><b>b</b></template></body></html>`, "text/html");
    assert.equal(out, `<html><body><template><p>a</p></template><template><b>b</b></template></body></html>`);
});

test("sanitizeMarkup: text/html の文書ではコメントを落とし、XML の文書では残す", () => {
    const body = `<noscript><!-- </noscript><img src="x" onerror="y()"/> --></noscript><p>a</p>`;
    assert.equal(clean(`<!-- top --><html><body>${body}</body></html>`, "text/html"),
        `<html><body><p>a</p></body></html>`);
    assert.equal(clean(wrap(body)), wrap(body));
});

test("sanitizeMarkup: 文書の中の parsererror という名前の要素では掃除をやめない", () => {
    const body = `<parsererror/><p onclick="x()">a</p><script>y()</script>`;
    assert.equal(clean(wrap(body)), wrap(`<parsererror/><p>a</p>`));
    assert.equal(clean(wrap(body), "application/xml"), wrap(`<parsererror/><p>a</p>`));
    assert.equal(clean(`<html><body>${body}</body></html>`, "text/html"), `<html><body><parsererror/><p>a</p></body></html>`);
});

test("sanitizeMarkup: XHTML・SVG・XML は同じ型で、HTML は text/html で読み、ほかの +xml は application/xml で読む", () => {
    parsedTypes.length = 0;
    clean(wrap("<p>a</p>"), "Application/XHTML+XML; charset=utf-8");
    clean(`<svg xmlns="http://www.w3.org/2000/svg"><rect/></svg>`, "image/svg+xml");
    clean(`<root/>`, "application/xml");
    clean(`<html><body><p>a</p></body></html>`, "text/html");
    clean(`<root/>`, "application/x-dtbncx+xml");
    assert.deepEqual(parsedTypes,
        ["application/xhtml+xml", "image/svg+xml", "application/xml", "text/html", "application/xml"]);
});

test("sanitizeMarkup: XML として読めない文書は text/html で読み直して掃除する", () => {
    const broken = `<html><body><p onclick="x()">a<script>y()</script></body></html>`;
    for (const type of ["application/xhtml+xml", "application/xml", "text/xml", "image/svg+xml", "application/x-dtbncx+xml"]) {
        parsedTypes.length = 0;
        assert.equal(clean(broken, type), `<html><body><p>a</p></body></html>`, type);
        assert.equal(parsedTypes.at(-1), "text/html", type);
    }
});

test("sanitizeMarkup: parsererror の語を含む読めない文書も text/html で読み直して掃除する", () => {
    const broken = `<html><body><parsererror/><p onclick="x()">a<script>y()</script></body></html>`;
    assert.equal(clean(broken), `<html><body><parsererror/><p>a</p></body></html>`);
});

test("sanitizeMarkup: 文書の型でないものは、読めなければ入力と同じ文字列を返す", () => {
    const broken = `<html><body><p onclick="x()">a<script>y()</script></body></html>`;
    assert.equal(clean(broken, "application/octet-stream"), broken);
    assert.equal(clean(broken, ""), broken);
});

test("sanitizeMarkup: text/html の文書では noscript を中身ごと落とす", () => {
    assert.equal(clean(`<html><body><noscript><p>n</p></noscript><p>a</p></body></html>`, "text/html"),
        `<html><body><p>a</p></body></html>`);
});

test("sanitizeMarkup: 接頭辞付きの parsererror 要素を含む文書も掃除する", () => {
    const body = `<x:parsererror xmlns:x="urn:x"/><p onclick="x()">a</p><script>y()</script>`;
    assert.equal(clean(wrap(body)), wrap(`<x:parsererror xmlns:x="urn:x"/><p>a</p>`));
});

// Node のスタブが構造を読めない文書（DTD を使うものなど）は、ブラウザでだけ確かめる。

test("sanitizeMarkup: parse や serialize が投げたら入力と同じ文字列を返す", () => {
    const input = wrap("<script>x()</script>");
    assert.equal(sanitizeMarkup(input, "application/xhtml+xml", { parse: () => { throw new Error("x"); }, serialize: stubSerialize }), input);
    assert.equal(sanitizeMarkup(input, "application/xhtml+xml", { parse: stubParse, serialize: () => { throw new Error("x"); } }), input);
});

// ---- installSanitizer --------------------------------------------------------

/// view.book と同じ形（transformTarget が EventTarget）の偽の本。foliate と同じく detail を event から読み直す。
function fakeBook() {
    const transformTarget = new EventTarget();
    return {
        transformTarget,
        async emitData(data, type) {
            const detail = { data, type };
            const ev = new CustomEvent("data", { detail });
            transformTarget.dispatchEvent(ev);
            return await ev.detail.data;
        },
        async emitLoad(detail) {
            const ev = new CustomEvent("load", { detail });
            transformTarget.dispatchEvent(ev);
            return await ev.detail.allow;
        },
    };
}

// installSanitizer は既定の DOM（DOMParser・XMLSerializer）を使うので、Node では globalThis に最小木を置く。
globalThis.DOMParser = class { parseFromString(text, type) { return dom.parse(text, type); } };
globalThis.XMLSerializer = class { serializeToString(doc) { return stubSerialize(doc); } };

test("installSanitizer: application/xml の章の文字列を掃除し、text/css はそのまま返す", async () => {
    const book = fakeBook();
    installSanitizer(book);
    const xml = wrap(`<p onclick="x()">a</p>`);
    assert.equal(await book.emitData(xml, "application/xml"), wrap(`<p>a</p>`));
    const css = `p { color: red } /* onclick="x()" <script> */`;
    assert.equal(await book.emitData(css, "text/css"), css);
});

test("installSanitizer: Promise<Blob 相当> の章も text() で読んで掃除する", async () => {
    const book = fakeBook();
    installSanitizer(book);
    const blobLike = { text: async () => wrap(`<script>x()</script><p>a</p>`) };
    assert.equal(await book.emitData(Promise.resolve(blobLike), "Application/XHTML+XML"), wrap(`<p>a</p>`));
});

test("installSanitizer: 読めない Blob 相当は元の Blob のまま返す", async () => {
    const book = fakeBook();
    installSanitizer(book);
    const blobLike = { text: async () => "\u0000\u0001 not markup" };
    assert.equal(await book.emitData(Promise.resolve(blobLike), "application/octet-stream"), blobLike);
    const brokenMarkup = { text: async () => `<html><body><p onclick="x()">a<script>y()</script></body></html>` };
    assert.equal(await book.emitData(Promise.resolve(brokenMarkup), "application/octet-stream"), brokenMarkup);
});

test("installSanitizer: 文字列で渡された読めない文書は、型によらず text/html で読み直して掃除する", async () => {
    const book = fakeBook();
    installSanitizer(book);
    const broken = `<html><body><p onclick="x()">a<script>y()</script></body></html>`;
    assert.equal(await book.emitData(broken, "application/octet-stream"), `<html><body><p>a</p></body></html>`);
    const blob = { text: async () => broken };
    assert.equal(await book.emitData(Promise.resolve(blob), "Application/XHTML+XML"), `<html><body><p>a</p></body></html>`);
});

test("installSanitizer: XML として表示される型（text/xsl を含む）の読めない Blob は text/html で読み直して掃除する", async () => {
    const book = fakeBook();
    installSanitizer(book);
    const broken = `<html><body><p onclick="x()">a<script>y()</script></body></html>`;
    for (const type of ["text/xsl", "Text/XSL; charset=utf-8", "text/xml", "application/rss+xml"]) {
        const blob = { text: async () => broken };
        assert.equal(await book.emitData(Promise.resolve(blob), type), `<html><body><p>a</p></body></html>`, type);
    }
});

test("installSanitizer: 中身の無い資源（null）・読めない Blob はそのまま返す", async () => {
    const book = fakeBook();
    installSanitizer(book);
    assert.equal(await book.emitData(Promise.resolve(null), "application/xhtml+xml"), null);
    assert.equal(await book.emitData(null, "application/xhtml+xml"), null);
    const failing = { text: async () => { throw new Error("read"); } };
    assert.equal(await book.emitData(Promise.resolve(failing), "application/xhtml+xml"), failing);
});

test("installSanitizer: 元の Promise が失敗したら失敗のまま返す", async () => {
    const book = fakeBook();
    installSanitizer(book);
    await assert.rejects(book.emitData(Promise.reject(new Error("gone")), "application/xhtml+xml"), /gone/);
});

test("installSanitizer: スクリプトの資源の読み込みを止め、ほかは止めない", async () => {
    const book = fakeBook();
    installSanitizer(book);
    assert.equal(await book.emitLoad({ type: "application/javascript", isScript: true, allow: true }), false);
    assert.equal(await book.emitLoad({ type: "application/xhtml+xml", isScript: false, allow: true }), true);
});

// ---- externalLinkTarget ------------------------------------------------------

test("externalLinkTarget: http と https だけを同じ文字列で返す", () => {
    assert.equal(externalLinkTarget("https://a.example/x"), "https://a.example/x");
    assert.equal(externalLinkTarget("http://a"), "http://a");
    assert.equal(externalLinkTarget("HTTPS://a.example/"), "HTTPS://a.example/");
});

test("externalLinkTarget: ほかのスキーム・相対・空は null", () => {
    for (const href of ["javascript:alert(1)", "data:text/html,x", "mailto:a@b", "ch2.xhtml",
        "blob:https://a.example/1234", "", undefined, null]) {
        assert.equal(externalLinkTarget(href), null, String(href));
    }
});
