// SPDX-License-Identifier: MIT
// The reader of a locked library: its pages never reach IndexedDB, and a page that was still loading
// when the document was hidden is loaded again on return. Readers of other libraries are unchanged.
// The reader runs against small stand-ins for the DOM, IndexedDB and fetch.
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- IndexedDB ---------------------------------------------------------------
const records = new Map();
let putCount = 0;
let deleteCount = 0;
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
            : { value, delete: () => { deleteCount++; records.delete(value.key); }, continue: step };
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
            delete: (key) => {
                deleteCount++;
                if (key?.lower === undefined) records.delete(key);
                else for (const k of [...records.keys()]) if (k >= key.lower && k <= key.upper) records.delete(k);
                setTimeout(() => t.oncomplete?.(), 0);
                return request(undefined);
            },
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
globalThis.IDBKeyRange = { only: (v) => ({ only: v }), bound: (lower, upper) => ({ lower, upper }) };

// ---- DOM ---------------------------------------------------------------------
let decode = async () => {};
class FakeElement {
    constructor(attrs = {}, children = []) {
        this.attrs = attrs;
        this.childNodes = [];
        this.style = {};
        this.clientWidth = 400;
        this.handlers = {};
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
    addEventListener(type, fn) { (this.handlers[type] ??= []).push(fn); }
    fire(type, event = {}) { for (const fn of this.handlers[type] ?? []) fn({ preventDefault() {}, ...event }); }
    querySelector(selector) { return this.find(selector.slice(1)); }
    setPointerCapture() {}
    releasePointerCapture() {}
    decode() { return decode(); }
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
let frameTime = 0;
globalThis.requestAnimationFrame = (fn) => setTimeout(() => fn(frameTime += 16), 0);
globalThis.cancelAnimationFrame = (id) => clearTimeout(id);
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
let refusePages = false;    // when set, pages are refused with the mark of a locked library
globalThis.fetch = async (url) => {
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
    if (refusePages) return new Response(null, { status: 403, headers: { "X-Library-Locked": "1" } });
    // respond("cut") stands for a connection dropped by the browser.
    const answer = holdPages(page) ? await gate : undefined;
    if (answer === "cut") throw new TypeError("Load failed");
    if (answer === "refuse") return new Response(null, { status: 403, headers: { "X-Library-Locked": "1" } });
    return new Response(new Blob([`page ${page}`]), { headers });
};

const idb = await import("../Sources/LibraryServer/Resources/web/idb.js");
const { PrefetchEngine, idbStore } = await import("../Sources/LibraryServer/Resources/web/prefetch.js");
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

beforeEach(async () => {
    location.hash = "";
    windowTarget.dispatchEvent(new Event("hashchange"));   // closes a reader left open by the previous test
    records.clear(); putCount = 0; deleteCount = 0; pageRequests = []; holdPages = () => false; refusePages = false;
    decode = async () => {};
});

function press(key) { document.dispatchEvent(Object.assign(new Event("keydown"), { key })); }
function visibility(hidden) { document.hidden = hidden; document.dispatchEvent(new Event("visibilitychange")); }
/// Runs fn while noting the engine that the reader made.
async function withEngine(fn) {
    let engine = null;
    const { setCurrentPage } = PrefetchEngine.prototype;
    PrefetchEngine.prototype.setCurrentPage = function (page) { engine = this; return setCurrentPage.call(this, page); };
    try { return await fn(() => engine); } finally { PrefetchEngine.prototype.setCurrentPage = setCurrentPage; }
}
const shownAlt = (root) => root.find("reader-page")?.attrs.alt;

test("reading a locked book never writes to IndexedDB", () => withEngine(async (engine) => {
    let broken = true;
    decode = async () => { if (broken) { broken = false; throw new Error("broken picture"); } };
    const { root, toasts, done } = await openReader({ locked: true });
    await done; await settle();
    assert.equal(pageRequests.filter((r) => r.page === 0).length, 2, "a broken picture is fetched again");
    press("ArrowRight"); await settle();
    const before = pageRequests.length;
    await engine().requestFullResolution(1); await settle();
    assert.equal(pageRequests.length, before + 1, "the full-size page is fetched");
    press("End"); await settle();
    press("ArrowLeft"); await settle();
    assert.match(shownAlt(root), /39/);
    hide(); show(true); await settle();
    location.hash = "#/libraries";
    windowTarget.dispatchEvent(new Event("hashchange"));
    await settle();
    assert.deepEqual([putCount, deleteCount, records.size], [0, 0, 0]);
    assert.deepEqual(toasts, []);
}));

test("clearing the cache from the settings also drops the pages in memory", async () => {
    const { root, toasts, done } = await openReader({ locked: true });
    await done; await settle();
    root.find("reader-gear").attrs.onClick();
    const requests = pageRequests.length;
    await root.find("reader-settings-btn").attrs.onClick();
    assert.equal(toasts.length, 1);
    press("ArrowRight"); await settle();
    assert.ok(pageRequests.slice(requests).some((r) => r.page === 1), "the next page is fetched again");
});

test("dragging to a page refused by the lock goes to the unlock screen after the release", async () => {
    holdPages = (p) => p > 0;
    const { root, done } = await openReader({ locked: true });
    await done; await settle();
    const opened = location.hash;
    const stage = root.find("reader-stage");
    const at = (clientX, timeStamp) => ({ pointerId: 1, clientX, clientY: 0, timeStamp });
    stage.fire("pointerdown", at(350, 0));
    stage.fire("pointermove", at(200, 50));
    refusePages = true;
    pageRequests.find((r) => r.page === 1).respond("refuse");
    await settle();
    assert.equal(location.hash, opened, "nothing happens while dragging");
    stage.fire("pointermove", at(50, 100));
    stage.fire("pointerup", at(50, 110));
    for (let i = 0; i < 10 && location.hash === opened; i++) await settle();
    assert.equal(location.hash, "#/lib/LOCKED");
});

test("closing a locked book leaves IndexedDB alone when the cache is cleared on exit", async () => {
    const { setReaderPref } = await import("../Sources/LibraryServer/Resources/web/prefs.js");
    setReaderPref("clearCacheOnExit", true);
    try {
        const { done } = await openReader({ locked: true });
        await done; await settle();
        records.set("x", { key: "x", book: `LOCKED|${nextBook}` });
        location.hash = "#/libraries";
        windowTarget.dispatchEvent(new Event("hashchange"));
        await settle();
        assert.equal(records.size, 1);
    } finally { setReaderPref("clearCacheOnExit", false); }
});

test("going back one page after a jump does not fetch it again", async () => {
    const { root, done } = await openReader({ locked: true });
    await done; await settle();
    press("End"); await settle();
    const before = pageRequests.length;
    press("ArrowLeft"); await settle();
    assert.match(shownAlt(root), /39/);
    assert.ok(!pageRequests.slice(before).some((r) => r.page === 38));
});

test("prefetching refused by the lock leaves the reader open until the next page", async () => {
    holdPages = (p) => p > 0;
    const { root, toasts, done } = await openReader({ locked: true });
    await done; await settle();
    const opened = location.hash;
    refusePages = true;
    for (const r of pageRequests) r.respond();
    await settle();
    assert.equal(location.hash, opened);
    assert.deepEqual(toasts, []);
    assert.ok(root.find("reader-page"));
    press("ArrowRight"); await settle();
    assert.equal(location.hash, "#/lib/LOCKED");
});

const RETURNS = {
    "pageshow from the back/forward cache": () => show(true),
    "pageshow of another kind": () => show(false),
    "the document becoming visible": () => visibility(false),
};
for (const [label, comeBack] of Object.entries(RETURNS)) {
    for (const when of ["before", "after"]) {
        test(`a page cut off while hidden is loaded on return: ${label}, failing ${when} it`, async () => {
            holdPages = () => true;
            const { root, toasts, done } = await openReader({ locked: true });
            await settle();
            const opened = location.hash;
            hide();
            const cut = [...pageRequests];
            const cutAll = async () => { for (const r of cut) r.respond("cut"); await settle(); };
            if (when === "before") await cutAll();
            assert.equal(location.hash, opened);
            assert.deepEqual(toasts, []);
            holdPages = () => false;
            comeBack();
            if (when === "after") await cutAll();
            await done; await settle();
            assert.ok(root.find("reader-page"), "the page is shown");
            assert.ok(root.find("reader-loading").classList.contains("hidden"));
            assert.equal(location.hash, opened);
            assert.deepEqual(toasts, []);
        });
    }
}

test("a page cut off while the tab is in the background is loaded when it is shown", async () => {
    holdPages = () => true;
    const { root, toasts, done } = await openReader({ locked: true });
    await settle();
    try {
        visibility(true);
        for (const r of pageRequests) r.respond("cut");
        await done; await settle();
        assert.deepEqual(toasts, []);
        holdPages = () => false;
        show(true);   // still in the background
        await settle();
        assert.equal(root.find("reader-page"), null);
    } finally { visibility(false); }
    await settle();
    assert.ok(root.find("reader-page"));
    assert.deepEqual(toasts, []);
});

test("both events of one return load the page once", async () => {
    holdPages = () => true;
    await openReader({ locked: true });
    await settle();
    hide();
    pageRequests = [];
    visibility(false);
    await settle();
    show(true);
    await settle();
    assert.equal(pageRequests.length, 1);
});

test("a locked reader that was not loading fetches nothing on return", async () => {
    const { root, done } = await openReader({ locked: true });
    await done; await settle();
    const shown = root.find("reader-page");
    const requests = pageRequests.length;
    hide(); show(true);
    hide(); show(false);
    visibility(true); visibility(false);
    await settle();
    assert.equal(pageRequests.length, requests);
    assert.equal(root.find("reader-page"), shown);
});

test("a failure is reported again once the reader is in use after pagehide", async () => {
    const { toasts, done } = await openReader({ locked: true });
    await done; await settle();
    hide();   // no pageshow follows; the document stays visible
    holdPages = (p) => p > 30;
    press("End"); await settle();
    pageRequests.at(-1).respond("cut");
    await settle();
    assert.equal(toasts.length, 1);
    assert.equal(location.hash, "#/lib/LOCKED");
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

test("a page still loading in a reader without a lock is left alone on return, and its failure is reported", async () => {
    holdPages = () => true;
    const { toasts, done } = await openReader({ locked: false });
    await settle();
    hide(); show(true);
    await settle();
    assert.equal(pageRequests.length, 1);
    hide();
    pageRequests[0].respond("cut");
    await done; await settle();
    assert.equal(toasts.length, 1);
    assert.equal(location.hash, "#/lib/OPEN");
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

test("a save that is still opening the database when the engine is stopped does not write", async () => {
    let release;
    openGate = new Promise((r) => { release = r; });
    // A fresh copy of the module, so that the database is not open yet.
    const fresh = await import("../Sources/LibraryServer/Resources/web/idb.js?stop");
    const engine = new PrefetchEngine({
        uuid: "OPEN", bookId: 900, pageCount: 3, maxw: 320, book: "OPEN|900", version: "v",
        tier3Enabled: false, cacheLimitBytes: 1e9, locked: false,
        fetchPageBlob: async () => ({ blob: { size: 1 }, noStore: false }),
        store: { ...idbStore, get: async () => null, put: fresh.putPage },
    });
    const page = engine.requestFullResolution(0);
    await settle();
    engine.stop();
    release();
    openGate = null;
    await page;
    assert.equal(putCount, 0);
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
