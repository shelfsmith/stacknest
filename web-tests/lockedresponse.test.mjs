// SPDX-License-Identifier: MIT
// api(): a 403 marked with X-Library-Locked drops the library key that the request carried and all
// saved pages of that library, also when no key was sent. When the stored key is no longer the one
// that was sent, nothing is dropped. A successful unlock drops the saved pages too.
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

const session = new Map();
const local = new Map();
globalThis.localStorage = {
    getItem: (k) => (local.has(k) ? local.get(k) : null),
    setItem: (k, v) => { local.set(k, String(v)); },
    removeItem: (k) => { local.delete(k); },
};
globalThis.sessionStorage = {
    getItem: (k) => (session.has(k) ? session.get(k) : null),
    setItem: (k, v) => { session.set(k, String(v)); },
    removeItem: (k) => { session.delete(k); },
};

const records = new Map();
globalThis.indexedDB = {
    open: () => {
        const r = { onsuccess: null };
        queueMicrotask(() => {
            r.result = { transaction };
            r.onsuccess();
        });
        return r;
    },
};
let failingRemovals = 0;   // how many of the next removals are rolled back
function transaction() {
    const t = { error: null };
    t.objectStore = () => ({
        delete: ({ lower, upper }) => {
            const fails = failingRemovals > 0 && failingRemovals--;
            setTimeout(() => {
                if (fails) { t.error = new Error("rolled back"); t.onabort?.(); return; }
                for (const k of [...records.keys()]) if (k >= lower && k <= upper) records.delete(k);
                t.oncomplete?.();
            }, 0);
            return {};
        },
    });
    return t;
}
globalThis.IDBKeyRange = { bound: (lower, upper) => ({ lower, upper }) };
const unhandled = [];
process.on("unhandledRejection", (e) => unhandled.push(e));

const { api, saveLibToken, libToken, unlockLibrary, fetchPageBlob, fetchCoverBlob } =
    await import("../Sources/LibraryServer/Resources/web/api.js");
const { PrefetchEngine, memoryStore } = await import("../Sources/LibraryServer/Resources/web/prefetch.js");
const { resetSession } = await import("../Sources/LibraryServer/Resources/web/session-reset.js");
const settle = () => new Promise((r) => setTimeout(r, 5));
const lockedReply = () => new Response("{}", { status: 403, headers: { "X-Library-Locked": "1" } });

beforeEach(() => {
    session.clear(); local.clear(); records.clear(); failingRemovals = 0;
    for (const [key, locked] of [["U1|1|0|full|v", true], ["U1|2|0|full|v", false], ["U2|1|0|full|v", true]]) {
        records.set(key, { key, locked });
    }
});

test("a locked reply drops the key it was sent with and all pages of that library", async () => {
    saveLibToken("U1", "OLD"); saveLibToken("U2", "OTHER");
    globalThis.fetch = async () => lockedReply();
    const res = await api("/libraries/U1/books", { libraryUUID: "U1" });
    assert.equal(res.status, 403);   // the caller still opens the unlock screen
    assert.equal(libToken("U1"), null);
    assert.equal(libToken("U2"), "OTHER");
    await settle();
    assert.deepEqual([...records.keys()], ["U2|1|0|full|v"]);
});

test("a locked reply to a request sent without a key drops the pages as well", async () => {
    globalThis.fetch = async () => lockedReply();
    await api("/libraries/U1/books", { libraryUUID: "U1" });
    await settle();
    assert.deepEqual([...records.keys()], ["U2|1|0|full|v"]);
});

test("a successful unlock drops the saved pages of that library; a refused one does not", async () => {
    globalThis.fetch = async () => new Response(null, { status: 403 });
    assert.equal(await unlockLibrary("U1", "x"), "refused");
    await settle();
    assert.equal(records.size, 3);
    globalThis.fetch = async () => new Response(JSON.stringify({ libraryToken: "NEW" }));
    assert.equal(await unlockLibrary("U1", "x"), "ok");
    await settle();
    assert.equal(libToken("U1"), "NEW");
    assert.deepEqual([...records.keys()], ["U2|1|0|full|v"]);
});

test("a late locked reply keeps a newer key and its pages", async () => {
    saveLibToken("U1", "OLD");
    let respond;
    globalThis.fetch = () => new Promise((r) => { respond = r; });
    const pending = api("/libraries/U1/books", { libraryUUID: "U1" });
    saveLibToken("U1", "NEW");
    respond(lockedReply());
    await pending; await settle();
    assert.equal(libToken("U1"), "NEW");
    assert.equal(records.size, 3);
});

test("a locked reply to a request sent without a key keeps a key stored meanwhile", async () => {
    let respond;
    globalThis.fetch = () => new Promise((r) => { respond = r; });
    const pending = api("/libraries/U1/books", { libraryUUID: "U1" });
    saveLibToken("U1", "NEW");
    respond(lockedReply());
    await pending; await settle();
    assert.equal(libToken("U1"), "NEW");
    assert.equal(records.size, 3);
});

test("a 403 without the mark, and a marked reply for no library, change nothing", async () => {
    saveLibToken("U1", "OLD");
    globalThis.fetch = async () => new Response("{}", { status: 403 });
    await api("/libraries/U1/books", { libraryUUID: "U1" });
    globalThis.fetch = async () => lockedReply();
    await api("/libraries/U1/unlock", { method: "POST" });
    await settle();
    assert.equal(libToken("U1"), "OLD");
    assert.equal(records.size, 3);
});

test("a removal that failed is tried again at the next locked reply, of any library", async () => {
    globalThis.fetch = async () => lockedReply();
    failingRemovals = 1;
    await api("/libraries/U1/books", { libraryUUID: "U1" });
    await settle();
    assert.equal(records.size, 3);
    assert.deepEqual([...local.values()], ['["U1"]']);
    await api("/libraries/U2/books", { libraryUUID: "U2" });
    await settle();
    assert.equal(records.size, 0);
    assert.equal(local.size, 0);
    assert.deepEqual(unhandled, []);
});

test("a removal that failed after unlocking is remembered", async () => {
    globalThis.fetch = async () => new Response(JSON.stringify({ libraryToken: "NEW" }));
    failingRemovals = 1;
    assert.equal(await unlockLibrary("U1", "x"), "ok");
    await settle();
    assert.deepEqual([...local.values()], ['["U1"]']);
    assert.deepEqual(unhandled, []);
});

// ---- The browser cache --------------------------------------------------------
/// The cache option of a page, a full-size page, a cover and a page without a version.
async function cacheModes(uuid) {
    const modes = [];
    globalThis.fetch = async (_url, options) => { modes.push(options.cache); return new Response("x"); };
    await fetchPageBlob(uuid, 1, 0, 1600, undefined, "v");
    await fetchPageBlob(uuid, 1, 0, undefined, undefined, "v");
    await fetchCoverBlob(uuid, 1, { maxw: 320, version: "v" });
    await fetchPageBlob(uuid, 1, 0, 1600);
    return modes;
}
const USUAL = [undefined, undefined, undefined, "reload"];
const BYPASS = ["no-store", "no-store", "no-store", "no-store"];

test("after a locked reply, pages and covers of that library bypass the browser cache", async () => {
    assert.deepEqual(await cacheModes("U5"), USUAL);
    saveLibToken("U5", "KEY");
    globalThis.fetch = async () => lockedReply();
    await assert.rejects(fetchPageBlob("U5", 1, 0, 1600, undefined, "v"), (e) => e.locked === true);
    assert.equal(libToken("U5"), null);
    assert.deepEqual(await cacheModes("U5"), BYPASS);
    assert.deepEqual(await cacheModes("U6"), USUAL, "another library");
    await resetSession({ reload: false });
    assert.deepEqual(await cacheModes("U5"), USUAL, "after pairing again");
});

test("a 403 without the mark does not change how pages are requested", async () => {
    globalThis.fetch = async () => new Response(null, { status: 403 });
    await assert.rejects(fetchPageBlob("U6", 1, 0, 1600, undefined, "v"));
    assert.deepEqual(await cacheModes("U6"), USUAL);
});

test("a page in the browser cache does not start prefetching again after a locked reply", async () => {
    const sent = [];
    globalThis.fetch = async (url, options) => {
        const page = Number(/\/pages\/(\d+)/.exec(url)[1]);
        sent.push(page);
        // Page 30 is in the browser cache; the server refuses everything.
        return page === 30 && options.cache !== "no-store" ? new Response("old") : lockedReply();
    };
    const engine = new PrefetchEngine({
        uuid: "U7", bookId: 1, pageCount: 100, maxw: 1600, book: "U7|1", version: "v",
        tier3Enabled: false, cacheLimitBytes: 1e9, locked: true, store: memoryStore(), fetchPageBlob,
    });
    await assert.rejects(engine.requestPage(0), (e) => e.locked === true);
    await assert.rejects(engine.requestPage(30), (e) => e.locked === true);
    engine.setCurrentPage(30);
    await settle();
    assert.deepEqual(sent, [0, 30]);
    engine.stop();
});
