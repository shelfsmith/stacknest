// SPDX-License-Identifier: MIT
// idb.js の getPage: 読み出しと atime の書き戻しを 1 つの readwrite のトランザクションで行う
// （別のトランザクションに分けると、その間に clearAll が入ったとき記録が書き戻されてしまう）。
// IndexedDB を最小のスタブに置き換え、get と put がどのトランザクションで呼ばれたかを記録する。
import { test } from "node:test";
import assert from "node:assert/strict";

const log = [];
let txSeq = 0;
const records = new Map([["k1", { key: "k1", book: "U|1", blob: "BYTES", bytes: 5, atime: 1 }]]);

function request(result) {
    const r = { result: undefined, onsuccess: null, onerror: null };
    queueMicrotask(() => { r.result = result; r.onsuccess && r.onsuccess(); });
    return r;
}

const fakeDB = {
    objectStoreNames: { contains: () => true },
    transaction: (_store, mode) => {
        const id = ++txSeq;
        return {
            objectStore: () => ({
                get: (key) => { log.push({ op: "get", tx: id, mode }); return request(records.get(key)); },
                put: (rec) => { log.push({ op: "put", tx: id, mode }); records.set(rec.key, rec); return request(rec.key); },
            }),
        };
    },
};
globalThis.indexedDB = {
    open: () => {
        const r = { result: undefined, onsuccess: null, onerror: null, onupgradeneeded: null };
        queueMicrotask(() => { r.result = fakeDB; r.onsuccess && r.onsuccess(); });
        return r;
    },
};

const { getPage } = await import("../Sources/LibraryServer/Resources/web/idb.js");

test("getPageUpdatesAccessTimeInTheSameTransaction", async () => {
    const blob = await getPage("k1");
    assert.equal(blob, "BYTES");
    const get = log.find((e) => e.op === "get");
    const put = log.find((e) => e.op === "put");
    assert.ok(put, "atime is written back");
    assert.equal(get.tx, put.tx, "get and put share one transaction");
    assert.equal(get.mode, "readwrite");
    assert.ok(records.get("k1").atime > 1);
});

test("getPageMissReturnsNullWithoutWriting", async () => {
    log.length = 0;
    assert.equal(await getPage("missing"), null);
    assert.equal(log.filter((e) => e.op === "put").length, 0);
});
