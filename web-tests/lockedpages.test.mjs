// SPDX-License-Identifier: MIT
// Pages of libraries opened with a library token are saved with a mark (locked: true)
// and dropped when leaving the reader, on page hide and at startup.
// IndexedDB is replaced with a small in-memory stub that supports cursors on the store
// and on the byBook index, delete and clear.
import { test } from "node:test";
import assert from "node:assert/strict";

const records = new Map();
let clearCalls = 0;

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
        const t = { oncomplete: null, onabort: null, onerror: null };
        setTimeout(() => t.oncomplete?.(), 0);
        t.objectStore = () => ({
            get: (key) => request(records.get(key)),
            put: (rec) => { records.set(rec.key, rec); return request(rec.key); },
            delete: (key) => { records.delete(key); return request(undefined); },
            clear: () => { clearCalls++; records.clear(); return request(undefined); },
            openCursor: () => cursorRequest([...records.values()]),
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
globalThis.IDBKeyRange = { only: (v) => ({ only: v }) };

const idb = await import("../Sources/LibraryServer/Resources/web/idb.js");
const { PrefetchEngine } = await import("../Sources/LibraryServer/Resources/web/prefetch.js");

function seed(uuid, bookId, apiIndex, locked) {
    const key = idb.cacheKey(uuid, bookId, apiIndex, 320, "v");
    records.set(key, { key, book: `${uuid}|${bookId}`, blob: "B", bytes: 1, atime: 1, locked });
    return key;
}

test("uuidOfKeyReturnsTheLibraryOfACacheKey", () => {
    assert.equal(idb.uuidOfKey(idb.cacheKey("U1", 3, 0, 320, "v")), "U1");
});

test("putPageStoresTheLockedMark", async () => {
    records.clear();
    await idb.putPage("k-locked", "U1|3", { size: 1 }, { locked: true });
    await idb.putPage("k-plain", "U1|3", { size: 1 });
    assert.equal(records.get("k-locked").locked, true);
    assert.equal(records.get("k-plain").locked, false);
});

test("purgeLockedPagesDropsMarkedPagesOfLibrariesNotKept", async () => {
    records.clear();
    const u1 = seed("U1", 3, 0, true);
    const u2 = seed("U2", 3, 0, true);
    const u3 = seed("U3", 3, 0, false);
    const removed = await idb.purgeLockedPages((u) => u === "U2");
    assert.equal(removed, 1);
    assert.equal(records.has(u1), false);
    assert.equal(records.has(u2), true);
    assert.equal(records.has(u3), true);
});

test("deleteLockedBookDropsOnlyMarkedPagesOfThatBook", async () => {
    records.clear();
    const a = seed("U1", 3, 0, true);
    const b = seed("U1", 3, 1, true);
    const plain = seed("U1", 3, 2, false);
    const other = seed("U1", 4, 0, true);
    const thirty = seed("U1", 30, 0, true);
    await idb.deleteLockedBook("U1", 3);
    assert.equal(records.has(a), false);
    assert.equal(records.has(b), false);
    assert.equal(records.has(plain), true);
    assert.equal(records.has(other), true);
    assert.equal(records.has(thirty), true);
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

function makeEngine(locked, putCalls) {
    return new PrefetchEngine({
        uuid: "U1", bookId: 3, pageCount: 10, maxw: 320, book: "U1|3", version: "v",
        tier3Enabled: false, cacheLimitBytes: 1e9, locked,
        getPage: async () => null,
        putPage: async (...args) => { putCalls.push(args); },
        fetchPageBlob: async () => ({ blob: { size: 1 }, noStore: false }),
    });
}

test("prefetchMarksLocked", async () => {
    const putCalls = [];
    const engine = makeEngine(true, putCalls);
    await engine.requestPage(0);
    await engine.requestFullResolution(1);
    engine.stop();
    assert.equal(putCalls.length, 2);
    for (const args of putCalls) assert.deepEqual(args[3], { locked: true });
});

test("prefetchLeavesUnlockedPagesUnmarked", async () => {
    const putCalls = [];
    const engine = makeEngine(false, putCalls);
    await engine.requestPage(0);
    await engine.requestFullResolution(1);
    engine.stop();
    assert.equal(putCalls.length, 2);
    for (const args of putCalls) assert.deepEqual(args[3], { locked: false });
});
