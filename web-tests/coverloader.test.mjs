// SPDX-License-Identifier: MIT
// 表紙を鍵付きの取得（Authorization・X-Library-Token のヘッダ）で読み、blob: の URL を
// メモリのキャッシュに持つ部品（cover-loader.js）と、api.js の取得の関数を確かめる。
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

// ---- ブラウザ API のスタブ（import より前に用意する） ----------------------
const local = new Map();
const session = new Map();
const mapStorage = (m) => ({
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => m.set(k, String(v)),
    removeItem: (k) => m.delete(k),
    key: (i) => [...m.keys()][i] ?? null,
    get length() { return m.size; },
});
globalThis.localStorage = mapStorage(local);
globalThis.sessionStorage = mapStorage(session);

const api = await import("../Sources/LibraryServer/Resources/web/api.js");
const { CoverCache, CoverLoader } = await import("../Sources/LibraryServer/Resources/web/cover-loader.js");

const WEB = new URL("../Sources/LibraryServer/Resources/web/", import.meta.url);

// ---- 共通の道具 ------------------------------------------------------------

function fakeURLs() {
    let n = 0;
    const revoked = [];
    return {
        revoked,
        createURL: (blob) => `blob:test/${++n}#${blob.tag ?? ""}`,
        revokeURL: (url) => revoked.push(url),
    };
}
const fakeBlob = (tag, size = 10) => ({ tag, size });

function fakeImg() {
    const listeners = {};
    return {
        dataset: {},
        src: "",
        isConnected: true,
        addEventListener(type, fn) { (listeners[type] ||= []).push(fn); },
        removeEventListener(type, fn) {
            listeners[type] = (listeners[type] || []).filter((f) => f !== fn);
        },
        fire(type) { for (const fn of (listeners[type] || []).slice()) fn(); },
    };
}

/// observe の差し替え。near(img) で「画面の近くに来た」、far(img) で「離れた」を起こす。
function fakeObserver() {
    const watchers = new Map();
    return {
        watchers,
        observe: (img, cb) => { watchers.set(img, cb); return () => watchers.delete(img); },
        near: (img) => watchers.get(img)?.(true),
        far: (img) => watchers.get(img)?.(false),
    };
}

/// fetchCover の差し替え。呼ばれた依頼を貯め、テストから resolve / reject する。
function deferredFetcher() {
    const calls = [];
    let inFlight = 0;
    let maxInFlight = 0;
    const fetchCover = (uuid, bookId, { maxw, version, signal }) => {
        inFlight++;
        maxInFlight = Math.max(maxInFlight, inFlight);
        let resolve, reject;
        const p = new Promise((res, rej) => { resolve = res; reject = rej; });
        const call = { uuid, bookId, maxw, version, signal, settled: false };
        const done = () => { if (!call.settled) { call.settled = true; inFlight--; } };
        call.resolve = (v) => { done(); resolve(v); };
        call.reject = (e) => { done(); reject(e); };
        signal?.addEventListener("abort", () => {
            const e = new Error("aborted"); e.name = "AbortError"; call.reject(e);
        });
        calls.push(call);
        return p;
    };
    return {
        calls, fetchCover,
        get inFlight() { return inFlight; },
        get maxInFlight() { return maxInFlight; },
    };
}

const flush = () => new Promise((r) => setTimeout(r, 0));

// ---- CoverCache ------------------------------------------------------------

test("CoverCache: 件数の上限を超えると古いものから返す", () => {
    const u = fakeURLs();
    const cache = new CoverCache({ maxEntries: 3, createURL: u.createURL, revokeURL: u.revokeURL });
    const keys = [1, 2, 3, 4].map((id) => cache.key("lib", id, 320, "v1"));
    const urls = keys.map((k, i) => cache.put(k, fakeBlob(`b${i}`)));
    assert.equal(cache.get(keys[0]), null);
    assert.deepEqual(u.revoked, [urls[0]]);
    assert.equal(cache.get(keys[3]), urls[3]);
});

test("CoverCache: get した物は新しい方へ動き、次に追い出されない", () => {
    const u = fakeURLs();
    const cache = new CoverCache({ maxEntries: 3, createURL: u.createURL, revokeURL: u.revokeURL });
    const k = (id) => cache.key("lib", id, 320, "v1");
    const u1 = cache.put(k(1), fakeBlob("1"));
    const u2 = cache.put(k(2), fakeBlob("2"));
    cache.put(k(3), fakeBlob("3"));
    assert.equal(cache.get(k(1)), u1);
    cache.put(k(4), fakeBlob("4"));
    assert.equal(cache.get(k(1)), u1);
    assert.equal(cache.get(k(2)), null);
    assert.deepEqual(u.revoked, [u2]);
});

test("CoverCache: バイト数の上限を超えると古いものから返す", () => {
    const u = fakeURLs();
    const cache = new CoverCache({ maxEntries: 100, maxBytes: 100, createURL: u.createURL, revokeURL: u.revokeURL });
    const k = (id) => cache.key("lib", id, 320, "v1");
    const u1 = cache.put(k(1), fakeBlob("1", 40));
    const u2 = cache.put(k(2), fakeBlob("2", 40));
    cache.put(k(3), fakeBlob("3", 40));
    assert.equal(cache.get(k(1)), null);
    assert.equal(cache.get(k(2)), u2);
    assert.deepEqual(u.revoked, [u1]);
});

test("CoverCache: キーに uuid が入る（同じ id・別の書庫は別の枠）", () => {
    const u = fakeURLs();
    const cache = new CoverCache({ createURL: u.createURL, revokeURL: u.revokeURL });
    assert.notEqual(cache.key("A", 1, 320, "v1"), cache.key("B", 1, 320, "v1"));
    assert.notEqual(cache.key("A", 1, 320, "v1"), cache.key("A", 1, 120, "v1"));
    assert.notEqual(cache.key("A", 1, 320, "v1"), cache.key("A", 1, 320, "v2"));
    cache.put(cache.key("A", 1, 320, "v1"), fakeBlob("a"));
    assert.equal(cache.get(cache.key("B", 1, 320, "v1")), null);
});

test("CoverCache: 同じキーをもう一度入れても今の URL を返し、使っている URL を返さない", () => {
    const u = fakeURLs();
    const cache = new CoverCache({ maxEntries: 2, maxBytes: 100, createURL: u.createURL, revokeURL: u.revokeURL });
    const k = cache.key("lib", 1, 320, "v1");
    const first = cache.put(k, fakeBlob("1", 40));
    const second = cache.put(k, fakeBlob("1b", 40));
    assert.equal(second, first);
    assert.deepEqual(u.revoked, []);
    // Bytes were not counted twice: another 40-byte entry still fits.
    cache.put(cache.key("lib", 2, 320, "v1"), fakeBlob("2", 40));
    assert.equal(cache.get(k), first);
});

test("CoverCache: clear で全部の URL を返す", () => {
    const u = fakeURLs();
    const cache = new CoverCache({ createURL: u.createURL, revokeURL: u.revokeURL });
    const a = cache.put(cache.key("A", 1, 320, "v1"), fakeBlob("a"));
    const b = cache.put(cache.key("A", 2, 320, "v1"), fakeBlob("b"));
    cache.clear();
    assert.deepEqual(u.revoked.sort(), [a, b].sort());
    assert.equal(cache.get(cache.key("A", 1, 320, "v1")), null);
});

// ---- api.js: fetchCoverBlob / fetchPageBlob ---------------------------------

function stubFetch(headers = {}) {
    const calls = [];
    globalThis.fetch = async (url, options) => {
        calls.push({ url, options });
        return {
            ok: true, status: 200,
            headers: { get: (k) => headers[k.toLowerCase()] ?? null },
            blob: async () => fakeBlob("net"),
        };
    };
    return calls;
}

test("fetchCoverBlob: URL に鍵を載せず、maxw と v だけを付ける", async () => {
    local.set("stacknest.token", "DEVICE");
    session.clear();
    const calls = stubFetch();
    const r = await api.fetchCoverBlob("lib-1", 42, { maxw: 320, version: "abc" });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, "/api/v1/libraries/lib-1/books/42/cover?maxw=320&v=abc");
    assert.doesNotMatch(calls[0].url, /token=|lt=/);
    assert.equal(calls[0].options.headers.Authorization, "Bearer DEVICE");
    assert.equal(calls[0].options.cache, undefined);
    assert.equal(calls[0].options.headers["X-Library-Token"], undefined);
    assert.equal(r.noStore, false);
    assert.equal(r.blob.tag, "net");
});

test("fetchCoverBlob: 施錠した書庫は X-Library-Token と cache: no-store", async () => {
    local.set("stacknest.token", "DEVICE");
    session.clear();
    api.saveLibToken("lib-1", "LIBTOKEN");
    const calls = stubFetch({ "cache-control": "no-store" });
    const r = await api.fetchCoverBlob("lib-1", 7, { maxw: 120, version: "v 2" });
    assert.equal(calls[0].url, "/api/v1/libraries/lib-1/books/7/cover?maxw=120&v=v%202");
    assert.equal(calls[0].options.cache, "no-store");
    assert.equal(calls[0].options.headers["X-Library-Token"], "LIBTOKEN");
    assert.equal(r.noStore, true);
    session.clear();
});

test("fetchCoverBlob: !ok は status 付きの Error", async () => {
    local.set("stacknest.token", "DEVICE");
    globalThis.fetch = async () => ({ ok: false, status: 403, headers: { get: () => null } });
    await assert.rejects(api.fetchCoverBlob("lib-1", 1, { maxw: 320, version: "v" }),
        (e) => e.status === 403);
});

test("fetchPageBlob: 施錠した書庫は cache: no-store（版があってもなくても）", async () => {
    local.set("stacknest.token", "DEVICE");
    session.clear();
    api.saveLibToken("lib-1", "LIBTOKEN");
    let calls = stubFetch();
    await api.fetchPageBlob("lib-1", 1, 0, 800, undefined, "v1");
    assert.equal(calls[0].options.cache, "no-store");
    calls = stubFetch();
    await api.fetchPageBlob("lib-1", 1, 0, 800, undefined, undefined);
    assert.equal(calls[0].options.cache, "no-store");
    session.clear();
});

test("fetchPageBlob: 施錠していない書庫は今までどおり（版不明だけ reload）", async () => {
    local.set("stacknest.token", "DEVICE");
    session.clear();
    let calls = stubFetch();
    await api.fetchPageBlob("lib-1", 1, 0, 800, undefined, "v1");
    assert.equal(calls[0].options.cache, undefined);
    calls = stubFetch();
    await api.fetchPageBlob("lib-1", 1, 0, 800, undefined, undefined);
    assert.equal(calls[0].options.cache, "reload");
});

// ---- CoverLoader -----------------------------------------------------------

function makeLoader({ maxEntries } = {}) {
    const u = fakeURLs();
    const cache = new CoverCache({ maxEntries, createURL: u.createURL, revokeURL: u.revokeURL });
    const obs = fakeObserver();
    const f = deferredFetcher();
    const loader = new CoverLoader({ cache, fetchCover: f.fetchCover, observe: obs.observe });
    return { u, cache, obs, f, loader };
}

test("CoverLoader: 同時の取得は 4 本を超えない", async () => {
    const { obs, f, loader } = makeLoader();
    const imgs = Array.from({ length: 10 }, () => fakeImg());
    imgs.forEach((img, i) => loader.attach(img, { uuid: "A", bookId: i + 1, maxw: 320, version: "v" }));
    imgs.forEach((img) => obs.near(img));
    await flush();
    assert.equal(f.calls.length, 4);
    for (let round = 0; round < 10; round++) {
        const open = f.calls.filter((c) => !c.settled);
        if (open.length === 0) break;
        open[0].resolve({ blob: fakeBlob(`b${open[0].bookId}`), noStore: false });
        await flush();
        assert.ok(f.inFlight <= 4);
    }
    while (f.calls.some((c) => !c.settled)) {
        f.calls.find((c) => !c.settled).resolve({ blob: fakeBlob("x"), noStore: false });
        await flush();
    }
    assert.equal(f.calls.length, 10);
    assert.ok(f.maxInFlight <= 4, `max in flight ${f.maxInFlight}`);
    assert.ok(imgs.every((img) => img.src.startsWith("blob:")));
});

test("CoverLoader: 取得の途中で cancelAll しても、次の依頼で 4 本を超えない", async () => {
    const { obs, f, loader } = makeLoader();
    const first = Array.from({ length: 10 }, () => fakeImg());
    first.forEach((img, i) => { loader.attach(img, { uuid: "A", bookId: i + 1, maxw: 320, version: "v" }); obs.near(img); });
    await flush();
    assert.equal(f.inFlight, 4);
    loader.cancelAll();
    const second = Array.from({ length: 10 }, () => fakeImg());
    second.forEach((img, i) => { loader.attach(img, { uuid: "B", bookId: i + 1, maxw: 320, version: "v" }); obs.near(img); });
    await flush();
    assert.ok(f.inFlight <= 4, `in flight ${f.inFlight}`);
    assert.equal(f.calls.filter((c) => c.uuid === "B").length, 4);
    assert.ok(f.calls.filter((c) => c.uuid === "A").every((c) => c.signal.aborted));
});

test("CoverLoader: 取り消した書庫の結果は、同じ img の新しい依頼を上書きしない", async () => {
    const { obs, f, loader } = makeLoader();
    // Use a fetcher that ignores abort, so the old result arrives after the new request.
    const late = [];
    loader.fetchCover = (uuid, bookId, opts) => new Promise((resolve) => late.push({ uuid, resolve, opts }));
    const img = fakeImg();
    loader.attach(img, { uuid: "A", bookId: 1, maxw: 320, version: "v" });
    obs.near(img);
    await flush();
    assert.equal(late.length, 1);
    loader.cancelAll();
    loader.attach(img, { uuid: "B", bookId: 1, maxw: 320, version: "v" });
    obs.near(img);
    await flush();
    assert.equal(late.length, 2);
    late[1].resolve({ blob: fakeBlob("B"), noStore: false });
    await flush();
    const bSrc = img.src;
    assert.match(bSrc, /#B$/);
    late[0].resolve({ blob: fakeBlob("A"), noStore: false });
    await flush();
    assert.equal(img.src, bSrc);
    void f;
});

test("CoverLoader: 結果より先に同じ img へ別の依頼が来たら、古い結果は入らない", async () => {
    const { obs, f, loader } = makeLoader();
    const img = fakeImg();
    loader.attach(img, { uuid: "A", bookId: 1, maxw: 320, version: "v" });
    obs.near(img);
    await flush();
    loader.attach(img, { uuid: "A", bookId: 2, maxw: 320, version: "v" });
    f.calls[0].resolve({ blob: fakeBlob("one"), noStore: false });
    await flush();
    assert.equal(img.src, "");
});

test("CoverLoader: 取得中の img に別の依頼が来たら、空いた枠で列の次を取りに行く", async () => {
    const { obs, f, loader } = makeLoader();
    const imgs = Array.from({ length: 5 }, () => fakeImg());
    imgs.forEach((img, i) => { loader.attach(img, { uuid: "A", bookId: i + 1, maxw: 320, version: "v" }); obs.near(img); });
    await flush();
    assert.equal(f.calls.length, 4);
    loader.attach(imgs[0], { uuid: "A", bookId: 99, maxw: 320, version: "v" });
    await flush();
    assert.equal(f.calls.length, 5);
    assert.equal(f.calls[4].bookId, 5);
});

test("CoverLoader: キャッシュにある表紙は attach の中で同期に src と onReady が済む", async () => {
    const { obs, f, loader } = makeLoader();
    const img1 = fakeImg();
    loader.attach(img1, { uuid: "A", bookId: 1, maxw: 320, version: "v" });
    obs.near(img1);
    await flush();
    f.calls[0].resolve({ blob: fakeBlob("one"), noStore: false });
    await flush();
    const img2 = fakeImg();
    let ready = null;
    loader.attach(img2, { uuid: "A", bookId: 1, maxw: 320, version: "v", onReady: (i) => { ready = i; } });
    assert.equal(img2.src, img1.src);
    assert.equal(ready, img2);
    assert.equal(f.calls.length, 1);
    assert.equal(obs.watchers.has(img2), false);
});

test("CoverLoader: 取得の後の onReady は src を入れた後に呼ぶ", async () => {
    const { obs, f, loader } = makeLoader();
    const img = fakeImg();
    let srcAtReady = null;
    loader.attach(img, { uuid: "A", bookId: 1, maxw: 320, version: "v", onReady: (i) => { srcAtReady = i.src; } });
    assert.equal(srcAtReady, null);
    obs.near(img);
    await flush();
    f.calls[0].resolve({ blob: fakeBlob("one"), noStore: false });
    await flush();
    assert.match(srcAtReady, /^blob:/);
    assert.equal(obs.watchers.has(img), false, "loaded img is no longer observed");
});

test("CoverLoader: noStore の結果はキャッシュに入れず、読み終えたら URL を返す", async () => {
    const { u, cache, obs, f, loader } = makeLoader();
    const img = fakeImg();
    loader.attach(img, { uuid: "A", bookId: 1, maxw: 320, version: "v" });
    obs.near(img);
    await flush();
    f.calls[0].resolve({ blob: fakeBlob("ns"), noStore: true });
    await flush();
    assert.match(img.src, /^blob:/);
    assert.equal(cache.get(cache.key("A", 1, 320, "v")), null);
    assert.deepEqual(u.revoked, []);
    img.fire("load");
    assert.deepEqual(u.revoked, [img.src]);
});

test("CoverLoader: 失敗（403・通信・401）は空の枠のままで、拒否を外へ出さない", async () => {
    const { obs, f, loader } = makeLoader();
    const imgs = [fakeImg(), fakeImg(), fakeImg()];
    let readyCount = 0;
    imgs.forEach((img, i) => {
        loader.attach(img, { uuid: "A", bookId: i + 1, maxw: 320, version: "v", onReady: () => { readyCount++; } });
        obs.near(img);
    });
    await flush();
    const e403 = new Error("HTTP 403"); e403.status = 403;
    f.calls[0].reject(e403);
    f.calls[1].reject(new api.NetworkError(new TypeError("offline")));
    f.calls[2].reject(new api.UnauthorizedError());
    await flush();
    assert.ok(imgs.every((img) => img.src === ""));
    assert.equal(readyCount, 0);
    assert.equal(f.inFlight, 0);
});

test("CoverLoader: まだ取りに行っていない表紙は、画面の近くから離れたら列から外す", async () => {
    const { obs, f, loader } = makeLoader();
    const imgs = Array.from({ length: 6 }, () => fakeImg());
    imgs.forEach((img, i) => { loader.attach(img, { uuid: "A", bookId: i + 1, maxw: 320, version: "v" }); obs.near(img); });
    await flush();
    assert.equal(f.calls.length, 4);
    obs.far(imgs[4]);
    f.calls[0].resolve({ blob: fakeBlob("1"), noStore: false });
    await flush();
    assert.equal(f.calls.length, 5);
    assert.equal(f.calls[4].bookId, 6);
});

test("CoverLoader: keep の依頼は cancelAll で止まらず、cancelAll({ all: true }) で止まる", async () => {
    const { obs, f, loader } = makeLoader();
    const img = fakeImg();
    loader.attach(img, { uuid: "A", bookId: 1, maxw: 320, version: "v", keep: true });
    obs.near(img);
    await flush();
    loader.cancelAll();
    assert.equal(f.calls[0].signal.aborted, false);
    loader.cancelAll({ all: true });
    assert.equal(f.calls[0].signal.aborted, true);
});

test("CoverLoader: cancelAll で進行中を止め、まだ近づいていない依頼の観察もやめる", async () => {
    const { obs, f, loader } = makeLoader();
    const near = Array.from({ length: 5 }, () => fakeImg());
    const far = Array.from({ length: 3 }, () => fakeImg());
    near.forEach((img, i) => { loader.attach(img, { uuid: "A", bookId: i + 1, maxw: 320, version: "v" }); obs.near(img); });
    far.forEach((img, i) => loader.attach(img, { uuid: "A", bookId: 100 + i, maxw: 320, version: "v" }));
    await flush();
    assert.equal(f.inFlight, 4);
    loader.cancelAll();
    await flush();
    assert.equal(f.inFlight, 0);
    assert.ok(f.calls.every((c) => c.signal.aborted));
    assert.equal(obs.watchers.size, 0, "no img stays observed");
    assert.equal(loader.live.size, 0, "no request keeps a detached img");
    assert.equal(f.calls.length, 4, "queued request was not started");
});

test("CoverLoader: detach で keep の依頼も止め、観察をやめて空いた枠を使う", async () => {
    const { obs, f, loader } = makeLoader();
    const detail = fakeImg();
    loader.attach(detail, { uuid: "A", bookId: 1, maxw: 320, version: "v", keep: true });
    obs.near(detail);
    const others = Array.from({ length: 4 }, () => fakeImg());
    others.forEach((img, i) => { loader.attach(img, { uuid: "A", bookId: i + 2, maxw: 320, version: "v" }); obs.near(img); });
    await flush();
    assert.equal(f.calls.length, 4);
    loader.detach(detail);
    await flush();
    assert.equal(f.calls[0].signal.aborted, true);
    assert.equal(obs.watchers.has(detail), false);
    assert.equal(f.calls.length, 5, "freed slot starts the next queued cover");
    f.calls[0].resolve({ blob: fakeBlob("late"), noStore: false });
    await flush();
    assert.equal(detail.src, "");
    loader.detach(fakeImg()); // unknown img: no-op
});

test("books.js: 書庫の画面を離れるときに表紙の取得を止める関数を app.js が呼ぶ", async () => {
    const books = await readFile(new URL("books.js", WEB), "utf8");
    assert.match(books, /export function cancelCoverLoads\(\)\s*\{\s*coverLoader\.cancelAll\(\);?\s*\}/);
    const app = await readFile(new URL("app.js", WEB), "utf8");
    assert.match(app, /if \(r\.name !== "lib"\) \{\s*stopLiveSync\(\);\s*cancelCoverLoads\(\);\s*\}/);
});

test("books.js: 詳細を閉じるときに表紙の依頼を外す", async () => {
    const books = await readFile(new URL("books.js", WEB), "utf8");
    const close = books.match(/function close\(\) \{[^}]*\}/);
    assert.ok(close);
    assert.match(close[0], /coverLoader\.detach\(coverEl\)/);
});

// ---- books.js が永続の鍵を読まない ------------------------------------------

test("books.js は deviceToken を import しない", async () => {
    const src = await readFile(new URL("books.js", WEB), "utf8");
    const imports = src.match(/import\s*\{[^}]*\}\s*from\s*["']\.\/api\.js["']/g) || [];
    assert.ok(imports.length > 0);
    for (const line of imports) assert.doesNotMatch(line, /\bdeviceToken\b/);
});
