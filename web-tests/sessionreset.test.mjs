// SPDX-License-Identifier: MIT
// session-reset.js: この端末の鍵・書庫の鍵・ページのキャッシュをまとめて消す処理と、
// api.js の 401・prefetch.js の停止・ほかのタブの storage イベントとのつながりを確かめる。
// localStorage・sessionStorage・location をスタブし、IndexedDB の消去は差し替えて数える。
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- ブラウザ API のスタブ（import より前に用意する） ----------------------
function makeStorage() {
    const m = new Map();
    return {
        _m: m,
        get length() { return m.size; },
        key: (i) => [...m.keys()][i] ?? null,
        getItem: (k) => (m.has(k) ? m.get(k) : null),
        setItem: (k, v) => m.set(k, String(v)),
        removeItem: (k) => m.delete(k),
    };
}
globalThis.localStorage = makeStorage();
globalThis.sessionStorage = makeStorage();
const locCalls = { replace: [], reload: 0 };
globalThis.location = {
    hash: "#/libraries",
    search: "",
    replace: (h) => { locCalls.replace.push(h); },
    reload: () => { locCalls.reload += 1; },
};

const reset = await import("../Sources/LibraryServer/Resources/web/session-reset.js");
const api = await import("../Sources/LibraryServer/Resources/web/api.js");
const { PrefetchEngine, idbStore } = await import("../Sources/LibraryServer/Resources/web/prefetch.js");

let clearAllCount = 0;
reset.__setClearAllForTesting(async () => { clearAllCount += 1; });

beforeEach(() => {
    localStorage._m.clear();
    sessionStorage._m.clear();
    locCalls.replace = [];
    locCalls.reload = 0;
    clearAllCount = 0;
});

function seed() {
    localStorage.setItem("stacknest.token", "DEVICE");
    localStorage.setItem("stacknest.sort", "title");
    sessionStorage.setItem("stacknest.libtoken.A", "LA");
    sessionStorage.setItem("stacknest.libtoken.B", "LB");
    sessionStorage.setItem("other.key", "keep");
}

test("resetRemovesCredentialsAndCache", async () => {
    seed();
    await reset.resetSession();
    assert.equal(localStorage.getItem("stacknest.token"), null);
    assert.equal(sessionStorage.getItem("stacknest.libtoken.A"), null);
    assert.equal(sessionStorage.getItem("stacknest.libtoken.B"), null);
    assert.equal(sessionStorage.getItem("other.key"), "keep");
    assert.equal(localStorage.getItem("stacknest.sort"), "title", "表示の設定は残す");
    assert.equal(clearAllCount, 1);
    assert.deepEqual(locCalls.replace, ["#/pair"]);
    assert.equal(locCalls.reload, 1);
});

test("resetForgetsThePageRemovalsToDo", async () => {
    const idb = await import("../Sources/LibraryServer/Resources/web/idb.js");
    globalThis.indexedDB = {
        open: () => {
            const r = {};
            queueMicrotask(() => {
                r.result = {
                    transaction: () => {
                        const t = {};
                        t.objectStore = () => ({ clear: () => { setTimeout(() => t.oncomplete(), 0); return {}; } });
                        return t;
                    },
                };
                r.onsuccess();
            });
            return r;
        },
    };
    localStorage.setItem("stacknest.pageRemovals", '["A"]');
    reset.__setClearAllForTesting(idb.clearAll);
    try { await reset.resetSession(); }
    finally {
        reset.__setClearAllForTesting(async () => { clearAllCount += 1; });
        delete globalThis.indexedDB;
    }
    assert.equal(localStorage.getItem("stacknest.pageRemovals"), null);
});

test("resetNavigatesWithoutReloadWhenAsked", async () => {
    seed();
    await reset.resetSession({ reload: false, navigate: "#/libraries" });
    assert.deepEqual(locCalls.replace, ["#/libraries"]);
    assert.equal(locCalls.reload, 0);
});

test("resetRunsHooksEvenIfOneThrows", async () => {
    let second = 0;
    reset.registerResetHook(() => { throw new Error("boom"); });
    reset.registerResetHook(async () => { second += 1; });
    await reset.resetSession();
    assert.equal(second, 1);
    assert.equal(clearAllCount, 1);
});

test("resetClearsInMemorySessionToken", async () => {
    localStorage.setItem("stacknest.token", "DEVICE");
    api.invalidateSessionToken();
    globalThis.fetch = async () => ({ ok: true, json: async () => ({ sessionToken: "SESS" }) });
    await api.ensureSessionToken();
    assert.equal(api.currentSessionToken(), "SESS");
    await reset.resetSession();
    assert.equal(api.currentSessionToken(), null);
});

test("concurrentResetsRunOnce", async () => {
    seed();
    await Promise.all([reset.resetSession(), reset.resetSession(), reset.resetSession()]);
    assert.equal(clearAllCount, 1);
    assert.equal(locCalls.reload, 1);
});

test("keepDeviceTokenOption", async () => {
    seed();
    await reset.resetSession({ keepDeviceToken: true });
    assert.equal(localStorage.getItem("stacknest.token"), "DEVICE");
    assert.equal(sessionStorage.getItem("stacknest.libtoken.A"), null);
    assert.equal(clearAllCount, 1);
});

test("only401Resets: 401 runs the reset and still throws UnauthorizedError", async () => {
    seed();
    globalThis.fetch = async () => ({ status: 401, ok: false });
    await assert.rejects(api.api("/libraries"), (e) => e instanceof api.UnauthorizedError);
    assert.equal(localStorage.getItem("stacknest.token"), null);
    assert.equal(clearAllCount, 1);
    assert.deepEqual(locCalls.replace, ["#/pair"]);
});

test("only401Resets: 500 keeps credentials and cache", async () => {
    seed();
    globalThis.fetch = async () => ({ status: 500, ok: false });
    const res = await api.api("/libraries");
    assert.equal(res.status, 500);
    assert.equal(localStorage.getItem("stacknest.token"), "DEVICE");
    assert.equal(sessionStorage.getItem("stacknest.libtoken.A"), "LA");
    assert.equal(clearAllCount, 0);
    assert.equal(locCalls.replace.length, 0);
});

test("only401Resets: network failure keeps credentials and cache", async () => {
    seed();
    globalThis.fetch = async () => { throw new TypeError("Failed to fetch"); };
    await assert.rejects(api.api("/libraries"), (e) => e instanceof api.NetworkError);
    assert.equal(localStorage.getItem("stacknest.token"), "DEVICE");
    assert.equal(clearAllCount, 0);
    assert.equal(locCalls.replace.length, 0);
});

function deferredFetch() {
    let release;
    const gate = new Promise((r) => { release = r; });
    let started;
    const startedP = new Promise((r) => { started = r; });
    // Ignores the abort signal on purpose so the response arrives after stop().
    const fetchPageBlob = async () => { started(); await gate; return { blob: "BYTES", noStore: false }; };
    return { fetchPageBlob, release, startedP };
}

function makeEngine(fetchPageBlob, puts) {
    return new PrefetchEngine({
        uuid: "U", bookId: 1, pageCount: 10, maxw: 800, book: "U|1", version: "v1",
        tier3Enabled: false, cacheLimitBytes: 1e9, fetchPageBlob,
        store: { ...idbStore, put: async (key) => { puts.push(key); } },
    });
}

test("prefetchSkipsStoreAfterStop: _fetch path", async () => {
    const puts = [];
    const d = deferredFetch();
    const engine = makeEngine(d.fetchPageBlob, puts);
    const p = engine._fetch(2, 0);
    await d.startedP;
    engine.stop();
    d.release();
    await p.catch(() => {});
    assert.equal(puts.length, 0);
});

test("prefetchSkipsStoreAfterStop: full-resolution path", async () => {
    const puts = [];
    const d = deferredFetch();
    const engine = makeEngine(d.fetchPageBlob, puts);
    const p = engine.requestFullResolution(2);
    await d.startedP;
    engine.stop();
    d.release();
    await p.catch(() => {});
    assert.equal(puts.length, 0);
});

test("prefetchStopsOnReset", async () => {
    const puts = [];
    const d = deferredFetch();
    const engine = makeEngine(d.fetchPageBlob, puts);
    const p = engine._fetch(3, 0);
    await d.startedP;
    await reset.resetSession({ reload: false });
    assert.equal(engine.stopped, true);
    d.release();
    await p.catch(() => {});
    assert.equal(puts.length, 0);
});

function fakeWindow() {
    const listeners = {};
    return {
        addEventListener: (type, fn) => { (listeners[type] ||= []).push(fn); },
        fire: (type, ev) => Promise.all((listeners[type] || []).map((fn) => fn(ev))),
    };
}

test("otherTabWatcher: device token removed in another tab", async () => {
    seed();
    const win = fakeWindow();
    reset.watchOtherTabs(win);
    // The other tab already removed it; this tab sees the event afterwards.
    localStorage.removeItem("stacknest.token");
    await win.fire("storage", { key: "stacknest.token", oldValue: "DEVICE", newValue: null });
    assert.equal(sessionStorage.getItem("stacknest.libtoken.A"), null);
    assert.equal(clearAllCount, 1);
    assert.deepEqual(locCalls.replace, ["#/pair"]);
    assert.equal(locCalls.reload, 1);
});

test("otherTabWatcher: device token changed keeps the new token", async () => {
    seed();
    localStorage.setItem("stacknest.token", "NEW");
    const win = fakeWindow();
    reset.watchOtherTabs(win);
    await win.fire("storage", { key: "stacknest.token", oldValue: "DEVICE", newValue: "NEW" });
    assert.equal(localStorage.getItem("stacknest.token"), "NEW");
    assert.equal(sessionStorage.getItem("stacknest.libtoken.B"), null);
    assert.equal(clearAllCount, 1);
    assert.deepEqual(locCalls.replace, ["#/libraries"]);
    assert.equal(locCalls.reload, 1);
});

test("otherTabWatcher: unrelated keys and unchanged values do nothing", async () => {
    seed();
    const win = fakeWindow();
    reset.watchOtherTabs(win);
    await win.fire("storage", { key: "stacknest.sort", oldValue: "a", newValue: "b" });
    await win.fire("storage", { key: "stacknest.token", oldValue: "DEVICE", newValue: "DEVICE" });
    assert.equal(clearAllCount, 0);
    assert.equal(locCalls.replace.length, 0);
    assert.equal(sessionStorage.getItem("stacknest.libtoken.A"), "LA");
});

test("prefetchPumpStopsLookingUpAfterStop", async () => {
    const puts = [];
    let lookups = 0;
    let fetches = 0;
    let engine;
    engine = new PrefetchEngine({
        uuid: "U", bookId: 1, pageCount: 10, maxw: 800, book: "U|1", version: "v1",
        tier3Enabled: false, cacheLimitBytes: 1e9,
        fetchPageBlob: async () => { fetches += 1; return { blob: "B", noStore: false }; },
        store: {
            ...idbStore,
            put: async (key) => { puts.push(key); },
            // The first cache lookup is still pending when stop() is called.
            get: async () => { lookups += 1; engine.stop(); return null; },
        },
    });
    engine.current = 0;
    engine._recompute();
    await engine._pump();
    assert.equal(lookups, 1, "no further cache lookups after stop()");
    assert.equal(fetches, 0);
    assert.equal(puts.length, 0);
});

test("only401Resets: 401 for a request sent with an older token keeps the newer token", async () => {
    seed();
    globalThis.fetch = async () => {
        // Another tab stored a new token while this request was in flight.
        localStorage.setItem("stacknest.token", "NEWER");
        return { status: 401, ok: false };
    };
    await assert.rejects(api.api("/libraries"), (e) => e instanceof api.UnauthorizedError);
    assert.equal(localStorage.getItem("stacknest.token"), "NEWER");
    assert.equal(sessionStorage.getItem("stacknest.libtoken.A"), null);
    assert.equal(clearAllCount, 1);
    assert.deepEqual(locCalls.replace, ["#/libraries"]);
    assert.equal(locCalls.reload, 1);
});
