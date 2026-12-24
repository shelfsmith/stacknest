// SPDX-License-Identifier: MIT
// リーダーを閉じた後（または別の本・画面へ移った後）に届いた結果は、成功も失敗も捨てる。
// 画面の行き先（location.hash）を変えず、文も出さず、作った objectURL を残さない。
// リーダーは DOM・fetch の小さな代わりの上で動かす。応答は試験が決めた時に返す。
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- DOM・保存先の代わり -----------------------------------------------------
let decode = async () => {};
class FakeElement extends EventTarget {
    constructor(attrs = {}, children = []) {
        super();
        this.attrs = attrs || {};
        this.childNodes = [];
        this.style = {};
        this.textContent = this.attrs.text ?? "";
        const classes = new Set((this.attrs.class ?? "").split(" ").filter(Boolean));
        this.classList = {
            add: (c) => classes.add(c), remove: (c) => classes.delete(c), contains: (c) => classes.has(c),
            toggle: (c, on) => (on ? classes.add(c) : classes.delete(c)),
        };
        if (this.attrs.onClick) this.addEventListener("click", this.attrs.onClick);
        this.append(...[].concat(children));
    }
    get firstChild() { return this.childNodes[0] ?? null; }
    append(...nodes) { for (const n of nodes) { this.childNodes.push(n); if (n instanceof FakeElement) n.parent = this; } }
    insertBefore(node, ref) { this.childNodes.splice(this.childNodes.indexOf(ref), 0, node); node.parent = this; }
    removeChild(node) { this.childNodes = this.childNodes.filter((n) => n !== node); }
    remove() { this.parent?.removeChild(this); this.parent = null; }
    setAttribute() {}
    decode() { return decode(); }
    querySelector(sel) { return this.all((n) => n.classList.contains(sel.slice(1)))[0] ?? null; }
    all(match) {
        return this.childNodes.filter((c) => c instanceof FakeElement)
            .flatMap((c) => [...(match(c) ? [c] : []), ...c.all(match)]);
    }
}
const el = (_tag, attrs, children) => new FakeElement(attrs, children);
function storage() {
    const m = new Map();
    return {
        getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => { m.set(k, String(v)); },
        removeItem: (k) => { m.delete(k); }, key: (i) => [...m.keys()][i] ?? null,
        get length() { return m.size; },
    };
}
globalThis.localStorage = storage();
globalThis.sessionStorage = storage();
globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: false }) });
globalThis.location = { hash: "", search: "" };
// vendor/foliate-js の読み込みに要る分。
globalThis.HTMLElement = class {};
globalThis.NodeFilter = {};
globalThis.customElements = { define() {}, get() {} };
globalThis.indexedDB = {
    open: () => {
        const r = {};
        queueMicrotask(() => { r.error = new Error("no database"); r.onerror?.(); });
        return r;
    },
};
const liveURLs = new Set();
let madeURLs = 0;
URL.createObjectURL = () => { const u = `blob:${++madeURLs}`; liveURLs.add(u); return u; };
URL.revokeObjectURL = (u) => { liveURLs.delete(u); };

const WEB = "../Sources/LibraryServer/Resources/web";
const { renderReader } = await import(`${WEB}/reader.js`);
await import(`${WEB}/epub-reader.js`);
(await import(`${WEB}/i18n.js`)).__setLangForTesting("ja");
const page = new FakeElement();
globalThis.document = Object.assign(new EventTarget(), {
    hidden: false, documentElement: page, createElement: () => new FakeElement(),
});

// ---- 通信の代わり --------------------------------------------------------------
const BACK = "#/lib/U?q=abc";
const LIST = "#/libraries";
const fail = (status) => new Response(null, { status });
const manifest = (extra = {}) => new Response(JSON.stringify(
    { pageCount: 1, direction: "ltr", format: "archive", etag: '"v1"', ...extra }));
const epub = () => manifest({ format: "epub", pageCount: 0 });

let replies;    // 種類 → その要求への応答を作る関数（本の番号を受け取る）。Promise を返せば待たせられる
let sent;       // 送った要求 { book, kind }
globalThis.fetch = async (url) => {
    const [, book, kind] = /\/books\/(\w+)\/([a-z-]+)/.exec(url);
    sent.push({ book: Number(book), kind });
    return (await replies[kind]?.(Number(book))) ?? new Response("{}");
};
function held() {
    let respond;
    const promise = new Promise((r) => { respond = r; });
    return { promise, respond };
}
const progressOf = (book) => sent.filter((s) => s.book === book && s.kind === "progress").length;

const settle = async () => { for (let i = 0; i < 20; i++) await new Promise((r) => setTimeout(r, 0)); };
function go(hash) { location.hash = hash; window.dispatchEvent(new Event("hashchange")); }

const root = new FakeElement();
let toasts;
let unshared;
/// 本を開く（hash を変えてから描く。app.js の route と同じ順）。待たずに返す。
function open(book, hash = `#/lib/U/read/${book}?p=1`) {
    go(hash);
    return renderReader("U", book, { from: BACK }, {
        el, appEl: () => root, toast: (s) => toasts.push(s),
        onLibraryUnshared: () => { unshared += 1; location.hash = LIST; },
    });
}
const readers = () => root.childNodes.length;
function nothingMoved(hash) {
    assert.equal(location.hash, hash);
    assert.deepEqual(toasts, []);
    assert.equal(unshared, 0);
}

beforeEach(async () => {
    replies = { manifest: () => manifest(), pages: () => new Response("page") };
    go(LIST);
    await settle();
    root.childNodes = [];
    sent = []; toasts = []; unshared = 0;
    decode = async () => {};
    liveURLs.clear();
});

// ---- ページ ---------------------------------------------------------------------

for (const status of [500, 403, 404]) {
    test(`閉じた後にページの取得が ${status} で終わっても動かない`, async () => {
        const h = held();
        replies.pages = () => h.promise;
        open(1);
        await settle();
        go(LIST);
        h.respond(fail(status));
        await settle();
        nothingMoved(LIST);
    });
}

test("閉じた後に画像が壊れていると分かっても動かない", async () => {
    const h = held();
    decode = () => h.promise.then(() => { throw new Error("broken"); });
    open(1);
    await settle();
    assert.equal(liveURLs.size, 1);
    go(LIST);
    h.respond();
    await settle();
    nothingMoved(LIST);
    assert.equal(liveURLs.size, 0);
});

test("閉じた後にページが届いたら、objectURL を解放し progress を送らない", async (ctx) => {
    const h = held();
    const madeBefore = madeURLs;
    replies.pages = () => h.promise;
    open(1);
    await settle();
    go(LIST);
    assert.equal(progressOf(1), 1, "閉じるときの 1 回");
    ctx.mock.timers.enable({ apis: ["setTimeout"] });
    h.respond(new Response("page"));
    for (let i = 0; i < 50; i++) await new Promise((r) => setImmediate(r));
    ctx.mock.timers.tick(5000);
    for (let i = 0; i < 50; i++) await new Promise((r) => setImmediate(r));
    assert.ok(madeURLs > madeBefore, "届いた画像の URL は作られた");
    assert.equal(liveURLs.size, 0);
    assert.equal(progressOf(1), 1);
    nothingMoved(LIST);
});

test("hash が変わった直後（hashchange の前）に届いた失敗も、行き先を上書きしない", async () => {
    const h = held();
    replies.pages = () => h.promise;
    open(1);
    await settle();
    location.hash = LIST;   // the event has not been delivered yet
    h.respond(fail(500));
    await settle();
    nothingMoved(LIST);
});

test("閉じていないリーダーでは、ページの失敗は今のまま戻る先へ", async () => {
    replies.pages = () => fail(500);
    await open(1);
    assert.equal(location.hash, BACK);
    assert.deepEqual(toasts, ["ページを読み込めませんでした"]);
});

// ---- manifest --------------------------------------------------------------------

for (const [label, reply] of [
    ["届いて", () => manifest({ damageNote: "壊れています" })], ["電子書籍で", epub],
    ["500 で終わって", () => fail(500)], ["404 で終わって", () => fail(404)],
]) {
    test(`manifest を待つ間に一覧へ移ったら、${label}も描かず動かない`, async () => {
        const h = held();
        replies.manifest = () => h.promise;
        const opened = open(1);
        go(LIST);
        h.respond(reply());
        await opened; await settle();
        nothingMoved(LIST);
        assert.equal(readers(), 0);
    });

    test(`read/1 の manifest を待つ間に read/12 を開いたら、${label}も read/12 のまま`, async () => {
        const h = held();
        replies.manifest = (book) => (book === 1 ? h.promise : manifest());
        const old = open(1);
        await open(12);
        const shown = root.firstChild;
        const hash = location.hash;
        h.respond(reply());
        await old; await settle();
        nothingMoved(hash);
        assert.ok(root.firstChild === shown);
        assert.deepEqual(sent.filter((s) => s.book === 1).map((s) => s.kind), ["manifest"]);
    });

    test(`同じ本を開き直したら、古い方が${label}も描かず動かない`, async () => {
        const h = held();
        let first = true;
        replies.manifest = () => { if (!first) return manifest(); first = false; return h.promise; };
        const old = open(1);
        await open(1);
        const shown = root.firstChild;
        const hash = location.hash;
        h.respond(reply());
        await old; await settle();
        nothingMoved(hash);
        assert.ok(root.firstChild === shown);
    });
}

test("read/1 を開いているときに read/12 へ移ると、read/1 は閉じる", async () => {
    await open(1);
    assert.equal(readers(), 1);
    go("#/lib/U/read/12");
    assert.equal(readers(), 0);
});

test("同じ本の hash の ? の後だけが変わっても閉じない", async () => {
    await open(1);
    go("#/lib/U/read/1?p=2");
    assert.equal(readers(), 1);
});

// ---- hash の読み方（app.js の parseRoute と同じ） --------------------------------------

for (const hash of ["#/lib/U/read/01", "#/lib/%55/read/1", "#lib/U//read/1/?p=1"]) {
    test(`${hash} の直リンクで開け、? の後が変わっても閉じず、一覧へ移ると閉じる`, async () => {
        await open(1, hash);
        assert.equal(root.all((n) => n.classList.contains("reader-page")).length, 1);
        go(`${hash.split("?")[0]}?p=2`);
        assert.equal(readers(), 1);
        go(LIST);
        assert.equal(readers(), 0);
        nothingMoved(LIST);
    });
    test(`${hash} の直リンクで電子書籍を開け、本体の失敗を知らせる`, async (ctx) => {
        ctx.mock.method(console, "error", () => {});   // the reader logs the failure
        replies.manifest = epub;
        replies.file = () => fail(500);
        await open(1, hash);
        assert.equal(readers(), 1);
        assert.deepEqual(toasts, ["本を開けませんでした"]);
    });
}

test("番号でない本の直リンクは、今までどおり 404 の文を出して一覧へ", async () => {
    replies.manifest = () => fail(404);
    await open(NaN, "#/lib/U/read/abc");
    assert.deepEqual(toasts, ["配信が停止されました"]);
    assert.equal(unshared, 1);
    assert.equal(location.hash, LIST);
});

test("isReaderHash: 書庫と本がルーターの読み方で一致するときだけ true", async () => {
    const { isReaderHash } = await import(`${WEB}/reader-hash.js`);
    for (const [hash, uuid, book, expected] of [
        ["#/lib/U/read/1", "U", 1, true], ["#/lib/U/read/1?p=3&from=%", "U", 1, true],
        ["#/lib/U/read/1/", "U", 1, true], ["#/lib/a%2Fb/read/1", "a/b", 1, true],
        ["#/lib/U/read/abc", "U", NaN, true], ["#/lib/U/read/abc", "U", 1, false],
        ["#/lib/U/read/12", "U", 1, false], ["#/lib/V/read/1", "U", 1, false],
        ["#/lib/U/read", "U", NaN, false], ["#/lib/U", "U", 1, false], ["#/libraries", "U", 1, false],
        ["", "U", 1, false], ["#/lib/%E0/read/1", "U", 1, false],
    ]) assert.equal(isReaderHash(hash, uuid, book), expected, hash);
});

// ---- 巻末 ------------------------------------------------------------------------

const nextVolume = () => new Response(JSON.stringify({ book: { id: 2, title: "次", lastPage: 0 } }));
/// 最終ページで先へ進み、「次の巻へ」を押す。
async function askNextVolume() {
    await open(1);
    document.dispatchEvent(Object.assign(new Event("keydown"), { key: "ArrowRight" }));
    root.all((n) => n.textContent === "次の巻へ")[0].dispatchEvent(new Event("click"));
    await settle();
}
for (const [label, reply] of [
    ["次の巻", nextVolume], ["最後の巻", () => new Response(JSON.stringify({ book: null }))], ["失敗", () => fail(500)],
]) {
    test(`閉じた後に「次の巻へ」の応答（${label}）が届いても動かない`, async () => {
        const h = held();
        replies.adjacent = () => h.promise;
        await askNextVolume();
        go(LIST);
        h.respond(reply());
        await settle();
        nothingMoved(LIST);
    });
}

test("閉じていなければ、「次の巻へ」で次の巻へ移る", async () => {
    replies.adjacent = nextVolume;
    await askNextVolume();
    assert.match(location.hash, /^#\/lib\/U\/read\/2\?p=1&from=/);
});

// ---- progress ----------------------------------------------------------------------

test("閉じるときに送った progress が 404 でも動かない", async () => {
    replies.progress = () => fail(404);
    await open(1);
    go(BACK);
    await settle();
    assert.equal(progressOf(1), 1);
    nothingMoved(BACK);
});

test("閉じていない間の progress の 404 は、今のまま配信の停止", async () => {
    replies.progress = () => fail(404);
    await open(1);
    document.hidden = true;
    try { document.dispatchEvent(new Event("visibilitychange")); } finally { document.hidden = false; }
    await settle();
    assert.equal(unshared, 1);
    assert.equal(location.hash, LIST);
});

// ---- 電子書籍 ------------------------------------------------------------------------

test("電子書籍の読み込み中に別の本を開いても、後の本の片付けが残る", async () => {
    const h = held();
    replies.manifest = (book) => (book === 1 ? epub() : manifest());
    replies.file = () => h.promise;
    const old = open(1);
    await settle();
    assert.equal(sent.at(-1).kind, "file");
    await open(2);
    h.respond(new Response("epub"));
    await old; await settle();
    assert.equal(progressOf(2), 0);
    await open(2);   // opening again closes the reader that is up
    assert.equal(progressOf(2), 1);
    nothingMoved("#/lib/U/read/2?p=1");
});

test("読み込み中の電子書籍を開き直すと、古い方はその場で閉じ、新しい方の表示を崩さない", async (ctx) => {
    ctx.mock.method(console, "error", () => {});   // the reader logs the failure
    const waiting = [];
    replies.manifest = epub;
    replies.file = () => { const h = held(); waiting.push(h); return h.promise; };
    const old = open(1);
    await settle();
    const before = root.firstChild;
    open(1);
    assert.equal(before.parent, null, "開き直した時点で古い方は閉じている");
    await settle();
    const shown = root.firstChild;
    waiting[0].respond(fail(500));
    await old; await settle();
    assert.ok(shown && root.firstChild === shown);
    assert.ok(page.classList.contains("sn-scroll-lock"));
    nothingMoved("#/lib/U/read/1?p=1");
});

test("電子書籍のリーダーの読み込み（import）を待つ間に離れたら、描かない", async () => {
    replies.manifest = () => ({
        ok: true, status: 200,
        // Leaves right after the manifest was accepted, while the module is being imported.
        json: async () => ({ pageCount: 0, get format() { go(LIST); return "epub"; } }),
    });
    await open(1);
    await settle();
    assert.equal(readers(), 0);
    assert.deepEqual(sent.map((s) => s.kind), ["manifest"]);
    nothingMoved(LIST);
});

for (const [label, reply] of [
    ["500", () => fail(500)],
    ["施錠", () => new Response(null, { status: 403, headers: { "X-Library-Locked": "1" } })],
]) {
    test(`電子書籍: hash が変わった直後（hashchange の前）に届いた失敗（${label}）でも動かない`, async (ctx) => {
        ctx.mock.method(console, "error", () => {});   // the reader logs the failure
        const h = held();
        replies.manifest = epub;
        replies.file = () => h.promise;
        const opened = open(1);
        await settle();
        location.hash = LIST;   // the event has not been delivered yet
        h.respond(reply());
        await opened; await settle();
        nothingMoved(LIST);
    });
}
