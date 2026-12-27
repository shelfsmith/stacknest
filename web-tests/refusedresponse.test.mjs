// SPDX-License-Identifier: MIT
// 403 の分け方: 施錠の印（X-Library-Locked: 1）のあるものだけを施錠として扱い、
// ほかは「サーバに断られました」としてほかの失敗と同じ道に流す（api.js・books.js・reader.js・epub-reader.js）。
// リーダーは DOM・fetch の小さな代わりの上で動かす。
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- DOM・保存先の代わり -----------------------------------------------------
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
        this.append(...[].concat(children));
    }
    get firstChild() { return this.childNodes[0] ?? null; }
    append(...nodes) { for (const n of nodes) { this.childNodes.push(n); if (n instanceof FakeElement) n.parent = this; } }
    insertBefore(node, ref) { this.childNodes.splice(this.childNodes.indexOf(ref), 0, node); node.parent = this; }
    removeChild(node) { this.childNodes = this.childNodes.filter((n) => n !== node); }
    remove() { this.parent?.removeChild(this); this.parent = null; }
    setAttribute() {}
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

const WEB = "../Sources/LibraryServer/Resources/web";
const api = await import(`${WEB}/api.js`);
const { openLibraryRoute } = await import(`${WEB}/books.js`);
const { renderReader } = await import(`${WEB}/reader.js`);
const { __setLangForTesting } = await import(`${WEB}/i18n.js`);
__setLangForTesting("ja");
// books.js・reader.js の読み込みには document が要らない。app.js は読み込まない。
globalThis.document = Object.assign(new EventTarget(), {
    hidden: false, documentElement: new FakeElement(), createElement: () => new FakeElement(),
});

const REFUSED = "サーバに断られました";
const LOCKED = "このライブラリはロックされています";
const locked = () => new Response(null, { status: 403, headers: { "X-Library-Locked": "1" } });
const refused = () => new Response(null, { status: 403 });
const settle = async () => { for (let i = 0; i < 20; i++) await new Promise((r) => setTimeout(r, 0)); };

beforeEach(() => { sessionStorage.removeItem("stacknest.libtoken.U"); });

// ---- api.js ------------------------------------------------------------------

test("isLockedResponse: 403 と施錠の印がそろったときだけ true", () => {
    assert.equal(api.isLockedResponse(locked()), true);
    assert.equal(api.isLockedResponse(refused()), false);
    assert.equal(api.isLockedResponse(new Response(null, { status: 404, headers: { "X-Library-Locked": "1" } })), false);
    assert.equal(api.isLockedResponse(new Response(null, { status: 403, headers: { "X-Library-Locked": "0" } })), false);
    assert.equal(api.isLockedResponse({ status: 403 }), false);
});

test("responseError: 印のある 403 は locked、ほかは locked でない", async () => {
    assert.equal((await api.responseError(locked())).locked, true);
    const e = await api.responseError(refused());
    assert.deepEqual([e.status, e.locked, e.message], [403, false, REFUSED]);
    const bare = await api.responseError({ status: 403 });
    assert.deepEqual([bare.locked, bare.message], [false, REFUSED]);
    const other = await api.responseError(new Response(null, { status: 500 }));
    assert.deepEqual([other.locked, other.message], [false, "HTTP 500"]);
});

test("responseError: 403 の本文に文があればその文を使う", async () => {
    const e = await api.responseError(new Response(
        JSON.stringify({ error: { message: "権限がありません", code: "x" } }), { status: 403 }));
    assert.deepEqual([e.locked, e.message, e.code], [false, "権限がありません", "x"]);
});

const REQUESTS = {
    fetchPageBlob: () => api.fetchPageBlob("U", 1, 0, 1600),
    fetchCoverBlob: () => api.fetchCoverBlob("U", 1),
    fetchBookFileBlob: () => api.fetchBookFileBlob("U", 1),
    postProgress: () => api.postProgress("U", 1, 0),
    postEPUBProgress: () => api.postEPUBProgress("U", 1, {}),
    postDirection: () => api.postDirection("U", 1, "rtl"),
    postPageLayout: () => api.postPageLayout("U", 1, 0, 1),
    fetchManifest: () => api.fetchManifest("U", 1),
};
for (const [name, call] of Object.entries(REQUESTS)) {
    test(`${name}: Error に status と locked が載る`, async () => {
        globalThis.fetch = async () => locked();
        await assert.rejects(call(), (e) => e.status === 403 && e.locked === true);
        globalThis.fetch = async () => refused();
        await assert.rejects(call(), (e) => e.status === 403 && e.locked === false && e.message === REFUSED);
    });
}

test("unlockLibrary: パスワード違いの印のある 403 だけ wrongPassword、ほかの断りは refused、鍵が届けば ok", async () => {
    const reply = (status, headers = {}, body = null) => new Response(body, { status, headers });
    const cases = [
        [reply(403, { "X-StackNest-Refusal": "password" }), "wrongPassword"],
        [reply(403, { "X-StackNest-Refusal": "other" }), "refused"],
        [reply(403, { "X-StackNest-Refusal": "password", "X-Library-Locked": "1" }), "refused"],
        [reply(400, { "X-StackNest-Refusal": "password" }), "refused"],
        [locked(), "refused"], [refused(), "refused"], [reply(400), "refused"],
        [reply(200, {}, "{}"), "refused"],
        [reply(200, {}, '{"libraryToken":"K"}'), "ok"],
    ];
    for (const [res, expected] of cases) {
        globalThis.fetch = async () => res;
        assert.equal(await api.unlockLibrary("U", "pw"), expected);
    }
    globalThis.fetch = async () => reply(429);
    await assert.rejects(api.unlockLibrary("U", "pw"), (e) => e.status === 429 && e.message === "HTTP 429");
});

// ---- 一覧 ---------------------------------------------------------------------

function routeDeps(extra) {
    const log = { locked: 0 };
    return { log, deps: {
        doc: { querySelector: () => null }, getHash: () => "#/lib/U", isFreshEntry: () => false,
        showSkeleton() {}, onLocked: () => { log.locked += 1; }, onUnshared: () => assert.fail("not unshared"),
        renderBooks: () => assert.fail("must not render"), ...extra,
    } };
}

test("openLibraryRoute: 印のある 403 は解錠へ", async () => {
    const { log, deps } = routeDeps({ probe: async () => locked() });
    await openLibraryRoute("U", {}, deps);
    assert.equal(log.locked, 1);
});

test("openLibraryRoute: 確かめの後の一覧の取得が印のある 403 でも解錠へ", async () => {
    const { log, deps } = routeDeps({
        probe: async () => new Response("{}"),
        renderBooks: async () => { throw await api.responseError(locked()); },
    });
    await openLibraryRoute("U", {}, deps);
    assert.equal(log.locked, 1);
});

test("openLibraryRoute: 印のない 403 は解錠にせず投げる", async () => {
    const { log, deps } = routeDeps({ probe: async () => refused() });
    await assert.rejects(openLibraryRoute("U", {}, deps), (e) => e.status === 403 && e.message === REFUSED);
    assert.equal(log.locked, 0);
});

/// 1 本目の route を hold の所で待たせ、その間に change を行ってから、1 本目に reply を返す。
async function lateReply(hold, reply, change) {
    let respond;
    let hash = "#/lib/U";
    let unshared = 0;
    const gate = new Promise((r) => { respond = r; });
    const { log, deps } = routeDeps({
        getHash: () => hash, onUnshared: () => { unshared += 1; },
        probe: hold === "probe" ? () => gate : async () => new Response("{}"),
        renderBooks: async () => { throw await api.responseError(await gate); },
    });
    const first = openLibraryRoute("U", {}, deps);
    await settle();
    if (change === "redraw") {
        await openLibraryRoute("U", {}, { ...deps, probe: async () => new Response("{}"), renderBooks: async () => {} });
    } else {
        hash = "#/libraries";
    }
    respond(reply());
    await first;
    assert.deepEqual([log.locked, unshared], [0, 0]);
}
const missing = () => new Response(null, { status: 404 });
for (const [change, label] of [["redraw", "後の描き直し"], ["leave", "別の画面"]]) {
    test(`openLibraryRoute: ${label}が引き受けた後の確かめの 403・404 は何もしない`, async () => {
        for (const reply of [locked, refused, missing]) await lateReply("probe", reply, change);
    });
    test(`openLibraryRoute: ${label}が引き受けた後の一覧の施錠は何もしない`, async () => {
        await lateReply("list", locked, change);
    });
}

// ---- リーダー ------------------------------------------------------------------

const BACK = "#/lib/U?q=abc";
let nextBook = 0;
/// 本を開く。replies は manifest・pages・file の応答を返す関数。
async function openReader(replies) {
    const bookId = ++nextBook;
    const start = `#/lib/U/read/${bookId}`;
    location.hash = start;
    globalThis.fetch = async (url) => {
        for (const [part, reply] of Object.entries(replies)) if (url.includes(`/${part}`)) return reply();
        return new Response("{}");
    };
    const root = new FakeElement();
    const toasts = [];
    await renderReader("U", bookId, { from: BACK }, {
        el, appEl: () => root, toast: (s) => toasts.push(s), onLibraryUnshared: () => toasts.push("unshared"),
    });
    await settle();
    return { root, toasts, start };
}
const manifest = (extra = {}) => () => new Response(JSON.stringify(
    { pageCount: 3, direction: "ltr", format: "archive", etag: '"v1"', ...extra }));

for (const [where, make] of [
    ["manifest", (r) => ({ manifest: r })],
    ["ページ", (r) => ({ manifest: manifest(), pages: r })],
]) {
    test(`リーダー: ${where} の印のある 403 は解錠の画面へ`, async () => {
        const { root, toasts } = await openReader(make(locked));
        assert.equal(location.hash, "#/lib/U");
        assert.deepEqual(toasts, [LOCKED]);
        assert.equal(root.childNodes.length, 0, "リーダーは片付いている");
    });
    test(`リーダー: ${where} の印のない 403 は文を出して戻る先へ`, async () => {
        const { toasts } = await openReader(make(refused));
        assert.equal(location.hash, BACK);
        assert.deepEqual(toasts, [REFUSED]);
    });
    test(`リーダー: ${where} の 404 は配信の停止（今のまま）`, async () => {
        const { toasts } = await openReader(make(() => new Response(null, { status: 404 })));
        assert.deepEqual(toasts, ["配信が停止されました", "unshared"]);
    });
}

test("リーダー: ページのほかの失敗は今の文で戻る先へ", async () => {
    const { toasts } = await openReader({ manifest: manifest(), pages: () => new Response(null, { status: 500 }) });
    assert.equal(location.hash, BACK);
    assert.deepEqual(toasts, ["ページを読み込めませんでした"]);
});

const epub = manifest({ format: "epub", pageCount: 0 });

test("電子書籍: 本体の印のある 403 は閉じて解錠の画面へ", async () => {
    const { root, toasts } = await openReader({ manifest: epub, file: locked });
    assert.equal(location.hash, "#/lib/U");
    assert.deepEqual(toasts, [LOCKED]);
    assert.equal(root.childNodes.length, 0);
});

test("電子書籍: 本体の印のない 403 は、ほかの失敗と同じ道で断られた文を出す", async (ctx) => {
    ctx.mock.method(console, "error", () => {});   // the reader logs the failure
    const { toasts, start } = await openReader({ manifest: epub, file: refused });
    assert.equal(location.hash, start);
    assert.deepEqual(toasts, [REFUSED]);
    const other = await openReader({ manifest: epub, file: () => new Response(null, { status: 500 }) });
    assert.deepEqual(other.toasts, ["本を開けませんでした"]);
});
