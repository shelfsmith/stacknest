// SPDX-License-Identifier: MIT
// Pages of libraries opened with a library token are kept in memory only, near the current page.
// Marked pages (locked: true) are dropped at startup, and all saved pages of a library can be dropped
// together; a removal that failed is tried again later.
// IndexedDB is replaced with a small in-memory stub that supports cursors on the store
// and on the byBook index, delete and clear.
import { test } from "node:test";
import assert from "node:assert/strict";

const records = new Map();
let clearCalls = 0;
let failingRemovals = 0;   // how many of the next removals are rolled back
let valuesRead = 0;        // records handed to a cursor
globalThis.localStorage = storage();

function storage() {
    const m = new Map();
    return {
        getItem: (k) => (m.has(k) ? m.get(k) : null),
        setItem: (k, v) => { m.set(k, String(v)); },
        removeItem: (k) => { m.delete(k); },
        dump: () => [...m.entries()],
        clear: () => m.clear(),
    };
}

function request(result) {
    const r = { result: undefined, onsuccess: null, onerror: null };
    queueMicrotask(() => { r.result = result; r.onsuccess && r.onsuccess(); });
    return r;
}

// Cursor over a snapshot of values; delete() removes the current record from the map.
function cursorRequest(values) {
    const r = { result: undefined, onsuccess: null, onerror: null };
    let i = 0;
    const step = () => {
        queueMicrotask(() => {
            if (i >= values.length) { r.result = null; r.onsuccess && r.onsuccess(); return; }
            const value = values[i++];
            valuesRead++;
            r.result = {
                value,
                delete: () => { records.delete(value.key); },
                continue: step,
            };
            r.onsuccess && r.onsuccess();
        });
    };
    step();
    return r;
}

function inRange(value, range) {
    if (range === undefined || range === null) return true;
    return value === range.only;
}

const fakeDB = {
    objectStoreNames: { contains: () => true },
    transaction: () => {
        const t = { oncomplete: null, onabort: null, onerror: null, error: null };
        // A removal takes effect when the transaction completes.
        let apply = () => {};
        const remove = (fn) => {
            if (failingRemovals > 0) { failingRemovals--; t.error = new Error("rolled back"); }
            else apply = fn;
            return request(undefined);
        };
        setTimeout(() => {
            if (t.error) { t.onabort?.(); return; }
            apply(); t.oncomplete?.();
        }, 0);
        t.objectStore = () => ({
            get: (key) => request(records.get(key)),
            put: (rec) => { records.set(rec.key, rec); return request(rec.key); },
            delete: (key) => remove(() => {
                if (key?.lower === undefined) { records.delete(key); return; }
                for (const k of [...records.keys()]) if (k >= key.lower && k <= key.upper) records.delete(k);
            }),
            clear: () => { clearCalls++; return remove(() => records.clear()); },
            openCursor: () => {
                if (failingRemovals > 0) { remove(); return cursorRequest([]); }
                return cursorRequest([...records.values()]);
            },
            index: (name) => ({
                openCursor: (range) => {
                    const field = name === "byBook" ? "book" : "atime";
                    const vals = [...records.values()].filter((v) => inRange(v[field], range));
                    if (field === "atime") vals.sort((a, b) => a.atime - b.atime);
                    return cursorRequest(vals);
                },
            }),
        });
        return t;
    },
};
globalThis.indexedDB = {
    open: () => {
        const r = { result: undefined, onsuccess: null, onerror: null, onupgradeneeded: null };
        queueMicrotask(() => { r.result = fakeDB; r.onsuccess && r.onsuccess(); });
        return r;
    },
};
globalThis.IDBKeyRange = { only: (v) => ({ only: v }), bound: (lower, upper) => ({ lower, upper }) };

const idb = await import("../Sources/LibraryServer/Resources/web/idb.js");
const { PrefetchEngine, idbStore, memoryStore, MEMORY_PAGE_LIMIT } = await import("../Sources/LibraryServer/Resources/web/prefetch.js");

function seed(uuid, bookId, apiIndex, locked) {
    const key = idb.cacheKey(uuid, bookId, apiIndex, 320, "v");
    records.set(key, { key, book: `${uuid}|${bookId}`, blob: "B", bytes: 1, atime: 1, locked });
    return key;
}

test("purgeLockedPages drops every marked page and keeps the others", async () => {
    records.clear();
    seed("U1", 3, 0, true);
    seed("U2", 3, 0, true);
    const plain = seed("U3", 3, 0, false);
    const without = seed("U3", 3, 1, undefined);
    assert.equal(await idb.purgeLockedPages(), 2);
    assert.deepEqual([...records.keys()], [plain, without]);
});

test("deleteLibraryPages drops all pages of that library only", async () => {
    records.clear();
    seed("U1", 3, 0, true);
    seed("U1", 4, 0, false);
    const other = seed("U10", 3, 0, false);
    const marked = seed("U2", 3, 0, true);
    valuesRead = 0;
    await idb.deleteLibraryPages("U1");
    assert.deepEqual([...records.keys()], [other, marked]);
    assert.equal(valuesRead, 0, "the pages are not read to be removed");
});

test("a removal that failed is remembered and done at the next startup", async () => {
    records.clear(); localStorage.clear();
    localStorage.setItem("stacknest.pageCacheMarked", "1");
    seed("U1", 3, 0, false);
    const other = seed("U10", 3, 0, false);
    failingRemovals = 1;
    await assert.rejects(idb.deleteLibraryPages("U1"), /rolled back/);
    assert.equal(records.size, 2);
    const noted = localStorage.dump().filter(([k]) => k !== "stacknest.pageCacheMarked");
    assert.deepEqual(noted.map(([, v]) => v), ['["U1"]'], "only the library id is written");

    failingRemovals = 2;   // the marked pages, then the library
    await idb.cleanUpSavedPages();
    assert.equal(records.size, 2);
    assert.equal(localStorage.dump().length, 2, "still remembered");

    await idb.cleanUpSavedPages();
    assert.deepEqual([...records.keys()], [other]);
    assert.equal(localStorage.dump().length, 1, "nothing left to do");
});

test("a removal that failed stays remembered when an earlier one completes after it", async () => {
    records.clear(); localStorage.clear();
    const first = idb.deleteLibraryPages("U1");
    const second = idb.deleteLibraryPages("U1");
    await first;
    assert.equal(localStorage.dump().length, 1, "the later one has not completed");
    await second;
    assert.equal(localStorage.dump().length, 0);
});

test("clearing every page forgets the removals to do, unless it failed", async () => {
    records.clear(); localStorage.clear();
    seed("U1", 3, 0, false);
    failingRemovals = 2;
    await assert.rejects(idb.deleteLibraryPages("U1"));
    await idb.clearAll();
    assert.equal(localStorage.dump().length, 1);
    await idb.clearAll();
    assert.equal(records.size, 0);
    assert.equal(localStorage.dump().length, 0);
});

test("pages are removed as before when localStorage cannot be used", async () => {
    const saved = globalThis.localStorage;
    const refuse = () => { throw new Error("no storage"); };
    for (const broken of [{ getItem: refuse, setItem: refuse, removeItem: refuse }, undefined]) {
        globalThis.localStorage = broken;
        try {
            records.clear();
            seed("U1", 3, 0, false);
            await idb.deleteLibraryPages("U1");
            assert.equal(records.size, 0);
            await idb.cleanUpSavedPages();
        } finally { globalThis.localStorage = saved; }
    }
    localStorage.clear();
    localStorage.setItem("stacknest.pageRemovals", "not a list");
    await idb.cleanUpSavedPages();
});

test("migrateUnmarkedCacheOnceClearsOnlyTheFirstTime", async () => {
    records.clear();
    seed("U9", 1, 0, undefined);
    const store = new Map();
    const storage = {
        getItem: (k) => (store.has(k) ? store.get(k) : null),
        setItem: (k, v) => { store.set(k, String(v)); },
    };
    const before = clearCalls;
    assert.equal(await idb.migrateUnmarkedCacheOnce(storage), true);
    assert.equal(clearCalls, before + 1);
    assert.equal(records.size, 0);
    assert.ok(store.has("stacknest.pageCacheMarked"));
    assert.equal(await idb.migrateUnmarkedCacheOnce(storage), false);
    assert.equal(clearCalls, before + 1);
});


// ---- The engine and its store -------------------------------------------------
const settle = async () => { for (let i = 0; i < 30; i++) await new Promise((r) => setTimeout(r, 0)); };
const lockedError = () => Object.assign(new Error("locked"), { status: 403, locked: true });

const settle1 = () => new Promise((r) => setTimeout(r, 0));

/// An engine whose requests are recorded. answer(page) may return a promise, or throw.
function makeEngine({ locked = true, answer = () => {}, ...ctx } = {}) {
    const requests = [];
    const store = locked ? memoryStore() : idbStore;
    const engine = new PrefetchEngine({
        uuid: "U1", bookId: 3, pageCount: 100, maxw: 320, book: "U1|3", version: "v",
        tier3Enabled: false, cacheLimitBytes: 1e9, locked, store,
        fetchPageBlob: async (_u, _b, page, maxw) => {
            requests.push(page);
            await answer(page);
            return { blob: { size: 1, page, maxw }, noStore: false };
        },
        ...ctx,
    });
    const held = async () => {
        const pages = [];
        for (let i = 0; i < 100; i++) if (await store.get(idb.cacheKey("U1", 3, i, 320, "v"))) pages.push(i);
        return pages;
    };
    const turnTo = async (page) => { await engine.requestPage(page); engine.setCurrentPage(page); await settle(); };
    return { engine, requests, held, turnTo, store };
}
const around = (p) => [p - 11, p - 10, p - 9, p - 2, p - 1, p, p + 1, p + 2, p + 3, p + 4, p + 5, p + 6, p + 9, p + 10, p + 11]
    .filter((i) => i >= 0 && i < 100);

test("a locked library keeps only the pages near the current one, in memory", async () => {
    records.clear();
    const { engine, requests, held, turnTo } = makeEngine();
    await turnTo(20);
    assert.deepEqual(await held(), around(20));
    await turnTo(60);
    assert.deepEqual(await held(), around(60), "pages out of range are dropped");
    requests.length = 0;
    await engine.requestPage(59);
    assert.deepEqual(requests, [], "the previous page is still there");
    engine.stop();
    assert.deepEqual(await held(), []);
    assert.equal(records.size, 0);
});

test("a full-size page is kept with its page and dropped with it", async () => {
    const { engine, store, turnTo } = makeEngine();
    const key = idb.cacheKey("U1", 3, 20, null, "v");
    await turnTo(20);
    await engine.requestFullResolution(20);
    await turnTo(21);
    assert.ok(await store.get(key));
    await turnTo(60);
    assert.equal(await store.get(key), null);
    engine.stop();
});

/// Every key held in memory, in both sizes.
async function heldKeys(store) {
    const keys = [];
    for (let i = 0; i < 400; i++) {
        for (const maxw of [320, null]) {
            const key = idb.cacheKey("U1", 3, i, maxw, "v");
            if (await store.get(key)) keys.push(key);
        }
    }
    return keys;
}

test("reading many pages without settling on one keeps a limited number in memory", async () => {
    const { engine, store, turnTo } = makeEngine({ pageCount: 400 });
    await turnTo(100);
    const near = [89, 90, 91, 98, 99, 100, 101, 102, 103, 104, 105, 106, 109, 110, 111];
    for (const p of near) await engine.requestFullResolution(p);
    await Promise.all(Array.from({ length: 200 }, (_, i) => engine.requestPage(200 + i)));
    const keys = await heldKeys(store);
    assert.ok(keys.length <= MEMORY_PAGE_LIMIT, `${keys.length} pages`);
    for (const p of near) {
        for (const maxw of [320, null]) assert.ok(keys.includes(idb.cacheKey("U1", 3, p, maxw, "v")), `page ${p}`);
    }
    assert.ok(keys.includes(idb.cacheKey("U1", 3, 399, 320, "v")), "the page asked for last");
    engine.stop();
});

test("the page about to be shown is kept when older replies arrive after it", async () => {
    const waiting = [];
    const { engine, requests, store } = makeEngine({
        pageCount: 400,
        answer: (p) => (p < 200 ? new Promise((r) => waiting.push(r)) : undefined),
    });
    const full = idb.cacheKey("U1", 3, 0, null, "v");
    await store.put(full, "U1|3", { size: 1 });
    const older = Array.from({ length: 150 }, (_, i) => engine.requestPage(i));
    await engine.requestPage(300);
    await engine.requestPage(301);
    for (const r of waiting.splice(1)) { r(); await settle1(); }
    assert.ok((await heldKeys(store)).length <= MEMORY_PAGE_LIMIT);
    assert.ok(await store.get(full), "page 0 is still being requested");
    requests.length = 0;
    await engine.requestPage(300); await engine.requestPage(301);
    assert.deepEqual(requests, []);
    engine.stop();
    for (const r of waiting) r();
    await Promise.all(older);
});

test("a few pages read elsewhere are dropped only when the current page changes", async () => {
    const { engine, held, turnTo } = makeEngine();
    await turnTo(20);
    await engine.requestPage(60);
    assert.deepEqual(await held(), [...around(20), 60]);
    engine.stop();
});

test("a page that arrives after stop() is not kept in memory", async () => {
    let release;
    const gate = new Promise((r) => { release = r; });
    const { engine, held } = makeEngine({ answer: () => gate });
    const page = engine.requestPage(1);
    await settle();
    engine.stop();
    release();
    await page;
    assert.deepEqual(await held(), []);
});

test("a locked library does not prefetch the whole book, even when the setting is turned on later", async () => {
    const { engine, requests, turnTo } = makeEngine({ tier3Enabled: true });
    await turnTo(20);
    engine.ctx.tier3Enabled = true;
    engine.setCurrentPage(20);
    await settle();
    assert.deepEqual([...requests].sort((a, b) => a - b), around(20));
    engine.stop();
});

test("a library without a lock still prefetches the whole book when set to", async () => {
    records.clear();
    const { engine, requests, turnTo } = makeEngine({ locked: false, tier3Enabled: true, pageCount: 40 });
    await turnTo(0);
    await settle(); await settle(); await settle();
    assert.equal(new Set(requests).size, 40);
    engine.stop();
    assert.equal(records.size, 40, "the saved pages stay after the reader is closed");
});

for (const locked of [true, false]) {
    test(`a prefetch refused by the lock stops prefetching and keeps nothing (locked: ${locked})`, async () => {
        records.clear();
        let relocked = false;
        const waiting = [];
        const { engine, requests, held, turnTo } = makeEngine({
            locked,
            answer: (page) => {
                if (relocked) throw lockedError();
                if (page > 20 && page < 24) return new Promise((r) => waiting.push(r));
            },
        });
        await engine.requestPage(20);
        engine.setCurrentPage(20);
        await settle();
        assert.equal(waiting.length, 3);
        relocked = true;
        waiting.shift()();       // 21 arrives; the next prefetch is refused
        await settle();
        const after = requests.length;
        if (locked) assert.deepEqual(await held(), []);
        const saved = records.size;
        for (const r of waiting) r();   // sent before the lock, arriving after it
        await settle();
        assert.equal(requests.length, after, "no further prefetching");
        if (locked) assert.deepEqual(await held(), []);
        assert.equal(records.size, saved, "late replies are not saved");
        await assert.rejects(engine.requestPage(21 + 10), (e) => e.locked === true);

        relocked = false;
        await turnTo(40);
        assert.ok((await held()).includes(41), "prefetching starts again once a page can be read");
        engine.stop();
    });
}

test("a request that was dropped does not take the place of the newer one", async () => {
    const waiting = [];
    const { engine, requests } = makeEngine({ answer: () => new Promise((r) => waiting.push(r)) });
    const first = engine.requestPage(1);
    await settle();
    engine.dropRequests();
    const second = engine.requestPage(1);
    await settle();
    waiting[0]();
    await first; await settle();
    engine.requestPage(2);   // unrelated
    assert.ok(engine.inFlight.has(1), "the newer request is still known");
    waiting[1]();
    await second;
    assert.deepEqual(requests.filter((p) => p === 1), [1, 1]);
    engine.stop();
});

test("a page requested before the library's pages were dropped is not saved after it", async () => {
    records.clear();
    let release;
    const gate = new Promise((r) => { release = r; });
    const { engine } = makeEngine({ locked: false, answer: () => gate });
    const page = engine.requestPage(1);
    await settle();
    await idb.deleteLibraryPages("U1");
    release();
    await page;
    assert.equal(records.size, 0);
    await engine.requestPage(2);
    assert.equal(records.size, 1);
    engine.stop();
});
