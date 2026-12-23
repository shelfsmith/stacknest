// SPDX-License-Identifier: MIT
// api(): a 403 marked with X-Library-Locked drops the library key that the request carried and the
// saved pages of that library. A key stored after the request was sent is kept.
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

const session = new Map();
globalThis.localStorage = { getItem: () => null, setItem: () => {}, removeItem: () => {} };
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
            r.result = { transaction: () => ({ objectStore: () => ({ openCursor }) }) };
            r.onsuccess();
        });
        return r;
    },
};
function openCursor() {
    const values = [...records.values()];
    const r = { onsuccess: null };
    const step = () => queueMicrotask(() => {
        const value = values.shift();
        r.result = value ? { value, delete: () => records.delete(value.key), continue: step } : null;
        r.onsuccess();
    });
    step();
    return r;
}

const { api, saveLibToken, libToken } = await import("../Sources/LibraryServer/Resources/web/api.js");
const settle = () => new Promise((r) => setTimeout(r, 5));
const lockedReply = () => new Response("{}", { status: 403, headers: { "X-Library-Locked": "1" } });

beforeEach(() => {
    session.clear(); records.clear();
    for (const [key, locked] of [["U1|1|0|full|v", true], ["U1|2|0|full|v", false], ["U2|1|0|full|v", true]]) {
        records.set(key, { key, locked });
    }
});

test("a locked reply drops the key it was sent with and the marked pages of that library", async () => {
    saveLibToken("U1", "OLD"); saveLibToken("U2", "OTHER");
    globalThis.fetch = async () => lockedReply();
    const res = await api("/libraries/U1/books", { libraryUUID: "U1" });
    assert.equal(res.status, 403);   // the caller still opens the unlock screen
    assert.equal(libToken("U1"), null);
    assert.equal(libToken("U2"), "OTHER");
    await settle();
    assert.deepEqual([...records.keys()], ["U1|2|0|full|v", "U2|1|0|full|v"]);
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
