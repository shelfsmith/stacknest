// SPDX-License-Identifier: MIT
// サーバが混み合って断ったとき（503 busy）、見ていた一覧を残してトーストだけを出す。
// app.js を小さな DOM の代わりの上で起動し、route → 取得 → 画面までを通して確かめる。
// setTimeout は node:test の mock.timers で進める（実時間で待たない）。
import { test, beforeEach, mock } from "node:test";
import assert from "node:assert/strict";

// ---- DOM の代わり（app.js・books.js が使う分だけ） --------------------------
class FakeNode extends EventTarget {
    constructor(tag) {
        super();
        this.tag = tag; this.nodeType = 1; this.childNodes = []; this.parent = null;
        this.className = ""; this.dataset = {}; this.attrs = {}; this.hidden = false;
        this.style = { setProperty() {} };
        this.classList = { add: (c) => { this.className += ` ${c}`; }, remove: () => {} };
    }
    get firstChild() { return this.childNodes[0] || null; }
    get isConnected() { return this === body || (!!this.parent && this.parent.isConnected); }
    get textContent() { return this.childNodes.map((c) => c.textContent).join(""); }
    set textContent(v) { this.replaceChildren(...(v === "" ? [] : [String(v)])); }
    append(...nodes) { for (const n of nodes) this.insertBefore(n, null); }
    insertBefore(n, ref) {
        const node = typeof n === "string" ? textNode(n) : n;
        node.remove();
        const at = ref ? this.childNodes.indexOf(ref) : this.childNodes.length;
        this.childNodes.splice(at, 0, node);
        node.parent = this;
    }
    replaceChildren(...nodes) { for (const c of [...this.childNodes]) c.remove(); this.append(...nodes); }
    removeChild(n) { n.remove(); }
    remove() {
        if (!this.parent) return;
        this.parent.childNodes.splice(this.parent.childNodes.indexOf(this), 1);
        this.parent = null;
    }
    setAttribute(k, v) { this.attrs[k] = v; if (k === "value") this.value = v; }
    focus() { document.activeElement = this; }
    setSelectionRange() {}
    click() { this.dispatchEvent(new Event("click")); }
    all(cls) {
        return this.childNodes.flatMap((c) => c.nodeType !== 1 ? []
            : [...(c.className.split(" ").includes(cls) ? [c] : []), ...c.all(cls)]);
    }
}
function textNode(s) {
    const n = new FakeNode("#text");
    n.nodeType = 3;
    Object.defineProperty(n, "textContent", { value: s });
    return n;
}
const body = new FakeNode("body");
const byId = {};
for (const id of ["app", "back-btn", "app-title", "toast-host"]) { byId[id] = new FakeNode("div"); body.append(byId[id]); }

const document = new EventTarget();
Object.assign(document, {
    body, documentElement: { style: { setProperty() {} }, clientWidth: 1000 }, activeElement: null,
    visibilityState: "visible",
    getElementById: (id) => byId[id] || null,
    createElement: (tag) => new FakeNode(tag),
    createElementNS: (_ns, tag) => new FakeNode(tag),
    createTextNode: textNode,
    querySelector: (sel) => body.all(sel.slice(1))[0] || null,
    querySelectorAll: () => [],
});
const window = new EventTarget();
let narrow = false;
Object.assign(window, {
    innerWidth: 1000, scrollY: 0, scrollTo() {},
    matchMedia: (q) => ({ matches: q.includes("767px") && narrow }),
});
let hash = "#/lib/U1";
const location = {
    get hash() { return hash; },
    set hash(v) {
        if (v === hash) return;
        hash = v;
        setImmediate(() => window.dispatchEvent(new Event("hashchange")));
    },
    search: "", pathname: "/", replace() {}, reload() {},
};
function storage() {
    const m = new Map();
    return {
        get length() { return m.size; }, key: (i) => [...m.keys()][i] ?? null,
        getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)),
        removeItem: (k) => m.delete(k), clear: () => m.clear(),
    };
}
const sources = [];
class FakeEventSource {
    static CONNECTING = 0;
    static CLOSED = 2;
    constructor() { this.readyState = 0; sources.push(this); }
    addEventListener(_name, fn) { this.notify = () => fn({ data: '{"library":"U1"}' }); }
    close() { this.readyState = 2; this.closed = true; }
}
const observers = [];
class FakeIntersectionObserver {
    constructor(fn) { this.fn = fn; observers.push(this); }
    observe() {}
    unobserve() {}
    disconnect() { this.stopped = true; }
}
let frame = 0;
Object.assign(globalThis, {
    document, window, location, localStorage: storage(), sessionStorage: storage(), EventSource: FakeEventSource,
    IntersectionObserver: FakeIntersectionObserver,
    requestAnimationFrame: (fn) => setImmediate(() => fn(frame += 100)),
    cancelAnimationFrame: (id) => clearImmediate(id),
});

// ---- サーバの代わり ---------------------------------------------------------
const BUSY_TEXT = "<b>混雑の文</b>";
const LOCKED = [403, {}, { "X-Library-Locked": "1" }];
const BUSY = [503, { error: { code: "busy", message: BUSY_TEXT } }];
let calls = [];
let answer = {};   // probe・list・facet を試験ごとに差し替える（[状態, 本文] か undefined）
globalThis.fetch = async (url) => {
    calls.push(url);
    const reply = ([status, value, headers]) => ({
        ok: status === 200, status, headers: new Headers(headers), json: async () => value,
    });
    if (url === "/api/v1/session") return reply([200, { sessionToken: "S", expiresIn: 1800 }]);
    if (url === "/api/v1/libraries") return reply([200, []]);
    if (url === "/api/v1/me") return reply(answer.me);
    if (url.endsWith("/unlock")) return reply(answer.unlock);
    if (url.includes("/facets/")) {
        const field = url.match(/facets\/(\w+)/)[1];
        return reply(answer.facet?.(field, url) || [200, [`${field}-value`]]);
    }
    if (url.includes("per=1") && !url.includes("per=100")) return reply(answer.probe || [200, {}]);
    const params = new URLSearchParams(url.split("?")[1]);
    const label = `本 q=${params.get("q")} sort=${params.get("sort")} page=${params.get("page")}`;
    return reply(answer.list || [200, { items: [{ id: 1, title: label }], total: 500, perPage: 100 }]);
};

localStorage.setItem("stacknest.token", "T");
mock.timers.enable({ apis: ["setTimeout"] });
const live = await import("../Sources/LibraryServer/Resources/web/livesync.js");
await import("../Sources/LibraryServer/Resources/web/app.js");
const { t } = await import("../Sources/LibraryServer/Resources/web/i18n.js");

async function flush() { for (let i = 0; i < 60; i++) await new Promise((r) => setImmediate(r)); }
async function tick(ms) { mock.timers.tick(ms); await flush(); }
const app = () => byId.app.textContent;
const screen = () => byId.app.all("books-screen")[0];
const toasts = () => byId["toast-host"].all("toast");
const retry = async () => { byId["toast-host"].all("toast-action")[0].click(); await flush(); };
const search = () => byId.app.all("books-search")[0];
const go = async (h) => { location.hash = h; await flush(); };
const type = async (text) => {
    search().focus();
    search().value = text;
    search().dispatchEvent(new Event("input"));
    await tick(300);
};
const listCalls = () => calls.filter((u) => u.includes("/books?")).length;

let booted = false;
/// 書庫 U1 の一覧が出ている状態から始める。
beforeEach(async () => {
    answer = {};
    narrow = false;
    document.visibilityState = "visible";
    document.activeElement = null;
    if (!booted) { booted = true; document.dispatchEvent(new Event("DOMContentLoaded")); await flush(); }
    await go("#/libraries");
    for (const k of ["view", "sort", "order", "scrollmode"]) localStorage.removeItem(`stacknest.books.${k}`);
    byId["toast-host"].replaceChildren();
    await go("#/lib/U1");
    assert.match(app(), /本 q= sort=title page=1/);
    sources.at(-1).onopen?.();
    calls = [];
});

for (const where of ["probe", "list"]) {
    test(`一覧が出ているときに ${where} が混雑で断られたら、画面を残して文を出し、再試行で頼んだ状態になる`, async () => {
        const before = screen();
        answer = { [where]: BUSY };
        await type("abc");
        assert.equal(location.hash, "#/lib/U1?q=abc");
        assert.ok(screen() === before, "同じ節が残る");
        assert.equal(search().value, "abc", "打った文字が残る");
        assert.ok(document.activeElement === search());
        assert.equal(toasts().length, 1);
        assert.ok(toasts()[0].textContent.includes(BUSY_TEXT));

        answer = {};
        await retry();
        assert.match(app(), /本 q=abc sort=title page=1/);
        assert.equal(search().value, "abc");
        assert.equal(toasts().length, 0);
    });
}

test("残した画面は、押さなくても 30 秒後に頼んだ状態になり、文も消える", async () => {
    answer = { list: BUSY };
    await go("#/lib/U1?page=2");
    answer = {};
    const n = listCalls();
    await tick(live.LIVE_SYNC_RETRY_MS - 1);
    assert.equal(listCalls(), n, "間を置かずに繰り返さない");
    await tick(1);
    assert.match(app(), /page=2/);
    assert.equal(toasts().length, 0);
    const done = listCalls();
    await tick(live.LIVE_SYNC_RETRY_MS * 2);
    assert.equal(listCalls(), done, "描けた後は繰り返さない");
});

test("隠れたタブでは待ち、見えたときに 1 回だけ試す", async () => {
    document.visibilityState = "hidden";
    answer = { list: BUSY };
    await go("#/lib/U1?page=2");
    answer = {};
    const n = listCalls();
    await tick(live.LIVE_SYNC_RETRY_MS * 3);
    assert.equal(listCalls(), n);
    document.visibilityState = "visible";
    document.dispatchEvent(new Event("visibilitychange"));
    document.dispatchEvent(new Event("visibilitychange"));
    await flush();
    assert.equal(listCalls(), n + 2, "確かめと一覧で 1 回分");
    assert.match(app(), /page=2/);
});

test("残した画面で前の検索語に打ち直したら、その検索に戻る", async () => {
    answer = { probe: BUSY };
    await type("abc");
    answer = {};
    await type("");
    assert.equal(location.hash, "#/lib/U1");
    assert.match(app(), /本 q= sort=title page=1/);
    assert.equal(search().value, "");
});

test("残した画面で同じ操作をもう一度したら、待たずに試し直す", async () => {
    const next = () => byId.app.all("pager-btn")[1];
    answer = { list: BUSY };
    next().click();
    await flush();
    assert.match(app(), /page=1/);
    answer = {};
    next().click();
    await flush();
    assert.match(app(), /page=2/);
});

test("ひとりでに起きた描き直しが続けて断られても、トーストは 1 枚のまま作り直さない", async () => {
    const before = screen();
    answer = { list: BUSY };
    sources.at(-1).notify();
    await tick(250);
    const first = toasts()[0];
    assert.ok(first);
    for (let i = 0; i < 3; i++) { sources.at(-1).notify(); await tick(250); }
    await tick(live.LIVE_SYNC_RETRY_MS);
    assert.ok(toasts().length === 1 && toasts()[0] === first);
    assert.ok(screen() === before);
    assert.equal(sources.at(-1).closed, undefined, "ライブ同期は生きている");
});

test("開いた後の張り直しが断られ、描き直しも混雑なら、画面を残して 30 秒後にライブ同期を張り直す", async () => {
    const before = screen();
    const count = sources.length;
    answer = { probe: BUSY };
    sources.at(-1).readyState = FakeEventSource.CLOSED;
    sources.at(-1).onerror();
    await flush();
    assert.ok(screen() === before);
    assert.equal(sources.length, count);
    await tick(live.LIVE_SYNC_RETRY_MS);
    assert.equal(sources.length, count, "まだ混雑");
    answer = {};
    await tick(live.LIVE_SYNC_RETRY_MS);
    assert.equal(sources.length, count + 1);
    assert.equal(sources.at(-1).closed, undefined);
});

test("残した後にほかの画面へ移ったら、待ちもトーストも残らない", async () => {
    answer = { list: BUSY };
    await go("#/lib/U1?page=2");
    answer = {};
    await go("#/libraries");
    assert.equal(toasts().length, 0);
    calls = [];
    await tick(live.LIVE_SYNC_RETRY_MS);
    assert.deepEqual(calls, []);
});

test("残した画面の無限スクロールは続きを読める", async () => {
    localStorage.setItem("stacknest.books.scrollmode", "infinite");
    await go("#/lib/U1?sort=series");
    const observer = observers.at(-1);
    answer = { list: BUSY };
    sources.at(-1).notify();
    await tick(250);
    assert.equal(observer.stopped, undefined);
    answer = {};
    observer.fn([{ isIntersecting: true }]);
    await flush();
    assert.match(app(), /sort=series page=1.*sort=series page=2/);
});

test("新しく入るとき（別の書庫）の混雑は、今のエラー画面と文を出す", async () => {
    answer = { probe: BUSY };
    await go("#/lib/U2");
    assert.equal(app(), t("エラーが発生しました。"));
    assert.equal(toasts().length, 1);
    assert.ok(toasts()[0].textContent.includes(BUSY_TEXT));
    answer = {};
    await retry();
    assert.match(app(), /本 q=/);
});

for (const [name, reply] of [
    ["500", [500, { error: { message: "だめ" } }]],
    ["code の無い 503", [503, {}]],
]) {
    test(`一覧が出ていても、${name} は今までどおりエラー画面`, async () => {
        answer = { list: reply };
        await go("#/lib/U1?page=2");
        assert.equal(app(), t("エラーが発生しました。"));
        assert.equal(toasts().length, 1);
    });
}

test("一覧が出ていても、施錠の 403 は解錠・404 は書庫の一覧（今のまま）", async () => {
    answer = { probe: LOCKED };
    await go("#/lib/U1?page=2");
    assert.ok(app().includes(t("ロックされたライブラリ")));
    answer = { list: [404, {}] };
    await go("#/lib/U1?page=3");
    assert.equal(location.hash, "#/libraries");
});

test("一覧が出ていても、施錠でない 403 は解錠にせず、断られた文を出す", async () => {
    answer = { probe: [403, {}] };
    await go("#/lib/U1?page=2");
    assert.ok(!app().includes(t("ロックされたライブラリ")));
    assert.equal(app(), t("エラーが発生しました。"));
    assert.ok(toasts()[0].textContent.includes(t("サーバに断られました")));
});

/// 無限スクロールの一覧を出し、続きの取得が reply で断られるところまで進める。
async function failNextPage(reply) {
    localStorage.setItem("stacknest.books.scrollmode", "infinite");
    await go("#/lib/U1?sort=series");
    const observer = observers.at(-1);
    answer = reply;
    calls = [];
    observer.fn([{ isIntersecting: true }]);
    await flush();
    return observer;
}

test("続きの読み込みが施錠で断られたら、再試行にせず解錠の画面になる", async () => {
    const observer = await failNextPage({ list: LOCKED, probe: LOCKED });
    assert.equal(observer.stopped, true);
    assert.equal(calls.length, 2, "続きの取得と、描き直しの確かめを 1 回ずつ");
    assert.ok(app().includes(t("ロックされたライブラリ")));
});

test("続きの読み込みが施錠でない 403 なら、一覧を残して再試行を出す", async () => {
    const before = await failNextPage({ list: [403, {}] });
    assert.equal(before.stopped, undefined);
    assert.equal(calls.length, 1);
    assert.ok(app().includes(t("読み込みに失敗しました。タップで再試行")));
});

test("画面を離れた後に続きの読み込みが施錠で断られても、描き直さない", async () => {
    localStorage.setItem("stacknest.books.scrollmode", "infinite");
    await go("#/lib/U1?sort=series");
    answer = { list: LOCKED };
    observers.at(-1).fn([{ isIntersecting: true }]);
    location.hash = "#/libraries";
    byId.app.replaceChildren();
    calls = [];
    await flush();
    assert.ok(calls.every((u) => !u.includes("/books?")), calls.join());
    assert.equal(calls.filter((u) => u === "/api/v1/libraries").length, 1);
});

// ---- ペアリング ----------------------------------------------------------------

test("確かめが 403 で断られたら、断られた文と「やめる」「もう一度」を出す", async () => {
    const saved = localStorage.getItem("stacknest.token");
    localStorage.removeItem("stacknest.token");
    const savedHistory = globalThis.history;
    globalThis.history = { replaceState: (_s, _t, url) => { hash = url.slice(url.indexOf("#")); } };
    answer = { me: [403, {}] };
    try {
        await go("#token=NEW");
        const overlay = () => body.all("pairing-overlay")[0];
        assert.ok(overlay().textContent.includes(t("サーバに断られました")));
        assert.ok(!overlay().textContent.includes(t("サーバに接続できません")));
        assert.equal(overlay().all("btn-secondary")[0].textContent, t("やめる"));
        assert.equal(overlay().all("btn-primary")[0].textContent, t("もう一度"));
        answer = { me: [500, {}] };
        overlay().all("btn-primary")[0].click();
        await flush();
        assert.ok(overlay().textContent.includes(t("サーバに接続できません")));
        overlay().all("btn-secondary")[0].click();
        await flush();
        assert.equal(overlay(), undefined);
        assert.equal(localStorage.getItem("stacknest.token"), null);
    } finally {
        localStorage.setItem("stacknest.token", saved);
        globalThis.history = savedHistory;
    }
});

// ---- 列 ---------------------------------------------------------------------

async function showColumns() {
    byId.app.all("seg-btn")[2].click();
    await flush();
    assert.ok(app().includes("genre-value"));
}

test("別のタブが表示を変えても、選ばれている表示のボタンは何もしない", async () => {
    await showColumns();
    await go("#/lib/U1?g=genre-value&page=2");
    const before = screen();
    localStorage.setItem("stacknest.books.view", "grid");
    calls = [];
    byId.app.all("seg-btn")[2].click();
    await flush();
    assert.equal(location.hash, "#/lib/U1?g=genre-value&page=2");
    assert.ok(screen() === before);
    assert.deepEqual(calls, []);
    assert.equal(localStorage.getItem("stacknest.books.view"), "grid");
});

test("表示の切り替えが断られて残した画面では、元の表示のボタンで戻せる", async () => {
    await showColumns();
    const before = screen();
    answer = { list: BUSY };
    byId.app.all("seg-btn")[0].click();
    await flush();
    assert.ok(screen() === before);
    assert.equal(localStorage.getItem("stacknest.books.view"), "grid");
    assert.equal(toasts().length, 1);
    answer = {};
    byId.app.all("seg-btn")[2].click();
    await flush();
    assert.equal(localStorage.getItem("stacknest.books.view"), "column");
    assert.ok(screen() !== before);
    assert.ok(app().includes("genre-value"));
    assert.equal(toasts().length, 0);
});

test("列: 描き直しが混雑で断られても、同じ条件の値が出ていれば残す（続けて断られても）", async () => {
    await showColumns();
    answer = { facet: () => BUSY };
    for (let i = 0; i < 2; i++) { sources.at(-1).notify(); await tick(250); }
    for (const f of ["genre", "author", "series"]) assert.ok(app().includes(`${f}-value`), f);
    assert.ok(!app().includes(BUSY_TEXT));
});

test("列: 条件が変わって値が無ければ文と再試行を出し、その列だけを取り直す", async () => {
    await showColumns();
    answer = { facet: (field) => (field === "genre" ? BUSY : null) };
    await type("abc");
    const column = byId.app.all("col")[0];
    assert.ok(column.textContent.includes(BUSY_TEXT));
    assert.ok(!column.textContent.includes("genre-value"));
    assert.ok(app().includes("author-value"));

    calls = [];
    const button = () => byId.app.all("col-retry")[0];
    assert.equal(button().textContent, t("再試行"));
    button().click();
    await flush();
    assert.equal(calls.length, 1);
    assert.match(calls[0], /facets\/genre\?q=abc/);
    assert.ok(column.textContent.includes(BUSY_TEXT), "まだ混雑なら文と再試行に戻る");

    answer = {};
    button().click();
    await flush();
    assert.ok(column.textContent.includes("genre-value"));
    assert.ok(!column.textContent.includes(BUSY_TEXT));
    assert.ok(!button());
});

// ---- 解錠の画面 -------------------------------------------------------------

for (const [name, unlock, text] of [
    ["パスワード違い", [403, {}, { "X-StackNest-Refusal": "password" }], "パスワードが違います"],
    ["ほかの理由の 403", [403, {}], "解錠できませんでした。パスワードか、接続先の設定を確かめてください"],
    ["鍵の無い 200", [200, {}], "解錠できませんでした。パスワードか、接続先の設定を確かめてください"],
    ["解錠できた", [200, { libraryToken: "K" }], null],
]) {
    test(`解錠の画面: ${name}`, async () => {
        answer = { probe: LOCKED, unlock };
        await go("#/lib/U1?q=locked");
        const overlay = byId.app.all("modal-overlay")[0];
        assert.ok(overlay);
        byId["lib-password"] = { value: "pw", focus() {} };
        try {
            answer = { unlock };
            overlay.all("modal")[0].dispatchEvent(new Event("submit", { cancelable: true }));
            await flush();
        } finally { delete byId["lib-password"]; }
        const line = overlay.all("modal-error")[0];
        assert.equal(overlay.isConnected, text !== null);
        assert.equal(line.hidden, text === null);
        if (text) assert.equal(line.textContent, t(text));
        sessionStorage.removeItem("stacknest.libtoken.U1");
    });
}
