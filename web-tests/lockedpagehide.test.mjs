// SPDX-License-Identifier: MIT
// Pages of a locked library after the page is hidden: nothing is written back to IndexedDB, and
// saving and prefetching start again when the page returns from the back/forward cache.
// The reader runs against small stand-ins for the DOM, IndexedDB and fetch.
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- IndexedDB ---------------------------------------------------------------
const records = new Map();
let putCount = 0;
let openGate = null;       // when set, the next open waits for it
let openFails = false;
let clearOutcome = "complete";   // "complete" | "abort"

function request(result) {
    const r = { result: undefined, onsuccess: null, onerror: null };
    queueMicrotask(() => { r.result = result; r.onsuccess?.(); });
    return r;
}
function cursorRequest(values) {
    const r = { result: undefined, onsuccess: null, onerror: null };
    let i = 0;
    const step = () => queueMicrotask(() => {
        const value = values[i++];
        r.result = value === undefined ? null
            : { value, delete: () => { records.delete(value.key); }, continue: step };
        r.onsuccess?.();
    });
    step();
    return r;
}
const fakeDB = {
    objectStoreNames: { contains: () => true },
    transaction: () => {
        const t = { oncomplete: null, onabort: null, onerror: null, error: null };
        t.objectStore = () => ({
            get: (key) => request(records.get(key)),
            put: (rec) => { putCount++; records.set(rec.key, rec); return request(rec.key); },
            delete: (key) => { records.delete(key); return request(undefined); },
            clear: () => {
                // The request succeeds first; the transaction then completes or aborts.
                setTimeout(() => {
                    if (clearOutcome === "complete") { records.clear(); t.oncomplete?.(); }
                    else { t.error = new Error("aborted"); t.onabort?.(); }
                }, 0);
                return request(undefined);
            },
            openCursor: () => cursorRequest([...records.values()]),
            index: (name) => ({
                openCursor: (range) => cursorRequest([...records.values()]
                    .filter((v) => name !== "byBook" || v.book === range.only)),
            }),
        });
        return t;
    },
};
globalThis.indexedDB = {
    open: () => {
        const r = { result: undefined, error: null, onsuccess: null, onerror: null, onupgradeneeded: null };
        const fails = openFails;
        Promise.resolve(openGate).then(() => {
            if (fails) { r.error = new Error("open failed"); r.onerror?.(); return; }
            r.result = fakeDB;
            r.onsuccess?.();
        });
        return r;
    },
};
globalThis.IDBKeyRange = { only: (v) => ({ only: v }) };

// ---- DOM ---------------------------------------------------------------------
class FakeElement {
    constructor(attrs = {}, children = []) {
        this.attrs = attrs;
        this.childNodes = [];
        this.style = {};
        this.textContent = attrs.text ?? "";
        const classes = new Set((attrs.class ?? "").split(" ").filter(Boolean));
        this.classList = {
            add: (c) => classes.add(c), remove: (c) => classes.delete(c), contains: (c) => classes.has(c),
        };
        this.append(...children);
    }
    get firstChild() { return this.childNodes[0] ?? null; }
    append(...nodes) { for (const n of nodes) { this.childNodes.push(n); if (n instanceof FakeElement) n.parent = this; } }
    insertBefore(node, ref) { this.childNodes.splice(this.childNodes.indexOf(ref), 0, node); node.parent = this; }
    removeChild(node) { this.childNodes = this.childNodes.filter((n) => n !== node); }
    remove() { this.parent?.removeChild(this); }
    setAttribute() {}
    addEventListener() {}
    find(cls) {
        if (this.classList.contains(cls)) return this;
        for (const c of this.childNodes) {
            const hit = c instanceof FakeElement ? c.find(cls) : null;
            if (hit) return hit;
        }
        return null;
    }
}
const el = (_tag, attrs, children) => new FakeElement(attrs, children);
const windowTarget = new EventTarget();
globalThis.window = Object.assign(windowTarget, { matchMedia: () => ({ matches: false }) });
globalThis.document = Object.assign(new EventTarget(), {
    hidden: false, documentElement: new FakeElement(),
});
globalThis.location = { hash: "" };
function storage() {
    const m = new Map();
    return {
        getItem: (k) => (m.has(k) ? m.get(k) : null),
        setItem: (k, v) => { m.set(k, String(v)); },
        removeItem: (k) => { m.delete(k); },
        key: (i) => [...m.keys()][i] ?? null,
        get length() { return m.size; },
    };
}
globalThis.localStorage = storage();
globalThis.sessionStorage = storage();

// ---- fetch -------------------------------------------------------------------
let pageRequests = [];      // { page, respond }
let holdPages = () => false;
let abortHeld = false;      // when set, a held request is rejected as soon as its signal aborts
globalThis.fetch = async (url, { signal } = {}) => {
    const headers = new Headers();
    if (url.endsWith("/manifest")) {
        return new Response(JSON.stringify({ pageCount: 40, direction: "ltr", format: "archive", etag: '"v1"' }), { headers });
    }
    const m = /\/pages\/(\d+)/.exec(url);
    if (!m) return new Response("{}", { headers });
    const page = Number(m[1]);
    const entry = { page };
    // Held replies ignore the abort signal: they stand for bytes that were already on their way.
    const gate = new Promise((resolve) => { entry.respond = resolve; });
    pageRequests.push(entry);
    if (holdPages(page)) {
        await (abortHeld ? Promise.race([gate, new Promise((_, reject) => {
            signal?.addEventListener("abort", () => reject(signal.reason));
        })]) : gate);
    }
    return new Response(new Blob([`page ${page}`]), { headers });
};

const idb = await import("../Sources/LibraryServer/Resources/web/idb.js");
const { PrefetchEngine } = await import("../Sources/LibraryServer/Resources/web/prefetch.js");
const { saveLibToken } = await import("../Sources/LibraryServer/Resources/web/api.js");
const { renderReader } = await import("../Sources/LibraryServer/Resources/web/reader.js");

const settle = async () => { for (let i = 0; i < 20; i++) await new Promise((r) => setTimeout(r, 0)); };
const savedPages = () => [...records.values()].map((r) => Number(r.key.split("|")[2])).sort((a, b) => a - b);
function hide() { windowTarget.dispatchEvent(new Event("pagehide")); }
function show(persisted) { windowTarget.dispatchEvent(Object.assign(new Event("pageshow"), { persisted })); }

let nextBook = 0;
async function openReader({ locked }) {
    const uuid = locked ? "LOCKED" : "OPEN";
    if (locked) saveLibToken(uuid, "KEY");
    location.hash = `#/lib/${uuid}/read/${++nextBook}`;
    const root = new FakeElement();
    const toasts = [];
    const done = renderReader(uuid, nextBook, {}, {
        el, appEl: () => root, toast: (s) => toasts.push(s), onLibraryUnshared: () => toasts.push("unshared"),
    });
    return { root, toasts, done };
}

beforeEach(() => {
    records.clear(); putCount = 0; pageRequests = []; holdPages = () => false; abortHeld = false;
});

test("a locked page that arrives after the page was hidden is not saved", async () => {
    holdPages = (p) => p > 0;
    const { done } = await openReader({ locked: true });
    await done; await settle();
    assert.deepEqual(savedPages(), [0]);
    assert.ok(pageRequests.length > 1, "prefetching started");
    hide();
    await settle();
    assert.deepEqual(savedPages(), []);
    for (const r of pageRequests) r.respond();
    await settle();
    assert.deepEqual(savedPages(), []);
});

test("nothing new is fetched while a locked reader is hidden", async () => {
    holdPages = (p) => p > 0;
    const { done } = await openReader({ locked: true });
    await done; await settle();
    hide();
    const before = pageRequests.length;
    for (const r of pageRequests) r.respond();
    await settle();
    assert.equal(pageRequests.length, before);
});

test("prefetching and saving start again when a locked reader returns", async () => {
    holdPages = (p) => p > 0;
    const { done, toasts } = await openReader({ locked: true });
    await done; await settle();
    hide();
    for (const r of pageRequests) r.respond();
    await settle();
    holdPages = () => false;
    show(true);
    await settle();
    assert.ok(savedPages().includes(1), "the next page is saved again");
    assert.deepEqual(toasts, []);
});

test("the current page is loaded again when the reader was hidden before it arrived", async () => {
    holdPages = () => true;
    const { root, toasts, done } = await openReader({ locked: true });
    await settle();
    assert.equal(root.find("reader-page"), null);
    hide();
    for (const r of pageRequests) r.respond();
    await settle();
    holdPages = () => false;
    show(true);
    await done; await settle();
    assert.ok(root.find("reader-page"), "the page is shown");
    assert.ok(root.find("reader-loading").classList.contains("hidden"));
    assert.deepEqual(toasts, []);
    assert.ok(savedPages().includes(0));
});

test("a reader hidden while a page is loading stays open and loads that page on return", async () => {
    abortHeld = true;
    holdPages = () => true;
    const { root, toasts, done } = await openReader({ locked: true });
    const opened = location.hash;
    await settle();
    hide();
    await settle();
    assert.equal(location.hash, opened);
    assert.deepEqual(toasts, []);
    holdPages = () => false;
    show(true);
    await done; await settle();
    assert.ok(root.find("reader-page"), "the page is shown");
    assert.equal(location.hash, opened);
    assert.deepEqual(toasts, []);
});

test("a reader of a library without a lock keeps saving across hide and return", async () => {
    holdPages = (p) => p > 0;
    const { done } = await openReader({ locked: false });
    await done; await settle();
    hide();
    holdPages = () => false;
    for (const r of pageRequests) r.respond();
    await settle();
    assert.ok(savedPages().includes(0));
    assert.ok(savedPages().includes(1));
    const requests = pageRequests.length;
    show(true);
    await settle();
    assert.equal(pageRequests.length, requests);
});

test("a locked reader stays suspended when the page is shown without coming back from the cache", async () => {
    const { done } = await openReader({ locked: true });
    await done; await settle();
    hide();
    await settle();
    const requests = pageRequests.length;
    show(false);
    await settle();
    assert.equal(pageRequests.length, requests);
    assert.deepEqual(savedPages(), []);
});

test("the return of a reader without a lock does not start prefetching", async () => {
    const { done } = await openReader({ locked: false });
    await done; await settle();
    hide();
    await settle();
    records.clear();   // prefetching again would have to fetch the pages
    const requests = pageRequests.length;
    show(true);
    await settle();
    assert.equal(pageRequests.length, requests);
});

function pressRight() {
    document.dispatchEvent(Object.assign(new Event("keydown"), { key: "ArrowRight" }));
}

test("turning a page resumes a locked reader that stayed visible after pagehide", async () => {
    const { root, toasts, done } = await openReader({ locked: true });
    await done; await settle();
    hide();
    await settle();
    const first = root.find("reader-page");
    pressRight();
    await settle();
    assert.notEqual(root.find("reader-page"), first, "the picture follows the page number");
    assert.equal(root.find("reader-page").attrs.alt.includes("2"), true);
    assert.ok(savedPages().includes(1));
    assert.deepEqual(toasts, []);
});

test("turning a page does not resume a locked reader while the document is hidden", async () => {
    const { done } = await openReader({ locked: true });
    await done; await settle();
    document.hidden = true;
    try {
        hide();
        await settle();
        const requests = pageRequests.length;
        pressRight();
        await settle();
        assert.equal(pageRequests.length, requests);
        assert.deepEqual(savedPages(), []);
    } finally { document.hidden = false; }
});

function engineContext(fetchPageBlob) {
    return {
        uuid: "LOCKED", bookId: 900, pageCount: 3, maxw: 320, book: "LOCKED|900", version: "v",
        tier3Enabled: false, cacheLimitBytes: 1e9, locked: true, fetchPageBlob,
    };
}

test("a full-size page that arrives while suspended, or from before it, is not saved", async () => {
    const waiting = [];
    const engine = new PrefetchEngine(engineContext(() => new Promise((resolve) => waiting.push(resolve))));
    const reply = { blob: { size: 1 }, noStore: false };
    const first = engine.requestFullResolution(0);
    const second = engine.requestFullResolution(1);
    await settle();
    engine.suspend();
    waiting[0](reply);
    assert.equal(await first, reply.blob);
    engine.resume();
    waiting[1](reply);
    assert.equal(await second, reply.blob);
    assert.equal(putCount, 0);
    const third = engine.requestFullResolution(2);
    await settle();
    waiting[2](reply);
    await third;
    assert.deepEqual(savedPages(), [2]);
    engine.stop();
});

test("a save that is still opening the database when the engine is suspended does not write", async () => {
    let release;
    openGate = new Promise((r) => { release = r; });
    // A fresh copy of the module, so that the database is not open yet.
    const fresh = await import("../Sources/LibraryServer/Resources/web/idb.js?suspend");
    const engine = new PrefetchEngine({
        ...engineContext(async () => ({ blob: { size: 1 }, noStore: false })),
        getPage: async () => null, putPage: fresh.putPage,
    });
    const page = engine.requestFullResolution(0);
    await settle();
    engine.suspend();
    const dropped = fresh.deleteLockedBook("LOCKED", 900);
    release();
    openGate = null;
    await page; await dropped;
    assert.equal(putCount, 0);
    engine.stop();
});

// ---- The one-time clearing of unmarked pages -----------------------------------
const MARK = "stacknest.pageCacheMarked";

test("the one-time clearing is marked as done only after its transaction completes", async () => {
    const s = storage();
    clearOutcome = "abort";
    assert.equal(await idb.migrateUnmarkedCacheOnce(s), false);
    assert.equal(s.getItem(MARK), null);
    clearOutcome = "complete";
    assert.equal(await idb.migrateUnmarkedCacheOnce(s), true);
    assert.equal(s.getItem(MARK), "1");
});

test("a failed open is tried again, and is not marked as cleared", async () => {
    const fresh = await import("../Sources/LibraryServer/Resources/web/idb.js?reopen");
    const s = storage();
    openFails = true;
    assert.equal(await fresh.migrateUnmarkedCacheOnce(s), false);
    assert.equal(s.getItem(MARK), null);
    await fresh.clearAll();   // does not throw
    openFails = false;
    assert.equal(await fresh.migrateUnmarkedCacheOnce(s), true);
    await fresh.putPage("k", "b", { size: 1 });
    assert.ok(records.has("k"));
});
