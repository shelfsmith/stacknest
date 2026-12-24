// SPDX-License-Identifier: MIT
// IndexedDB バイトキャッシュ。圧縮済みページバイト列を Blob で保存する。
// HTTPS 限定の Cache Storage API は使わず IndexedDB（HTTP でも動く）。将来 HTTPS 化で差し替え可能な薄い層。
const DB_NAME = "stacknest";
const STORE = "pages";
let dbPromise = null;

function openDB() {
    if (dbPromise) return dbPromise;
    const opening = new Promise((resolve, reject) => {
        const req = indexedDB.open(DB_NAME, 1);
        req.onupgradeneeded = () => {
            const db = req.result;
            if (!db.objectStoreNames.contains(STORE)) {
                const os = db.createObjectStore(STORE, { keyPath: "key" });
                os.createIndex("byAtime", "atime");
                os.createIndex("byBook", "book");
            }
        };
        req.onsuccess = () => resolve(req.result);
        req.onerror = () => reject(req.error);
    });
    dbPromise = opening;
    // Do not remember a failed open: the next call tries again.
    opening.catch(() => { if (dbPromise === opening) dbPromise = null; });
    return opening;
}
function tx(db, mode) { return db.transaction(STORE, mode).objectStore(STORE); }
function reqP(r) { return new Promise((res, rej) => { r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error); }); }

export function cacheKey(uuid, bookId, apiIndex, maxw, version) {
    return `${uuid}|${bookId}|${apiIndex}|${maxw ?? "full"}|${version ?? ""}`;
}
export async function getPage(key) {
    try {
        const db = await openDB();
        // Read and update atime in one readwrite transaction, inside the success callback,
        // so a clearAll() cannot run in between and have the record written back afterwards.
        const rec = await new Promise((resolve, reject) => {
            const store = tx(db, "readwrite");
            const r = store.get(key);
            r.onsuccess = () => {
                const found = r.result;
                if (found) {
                    try { found.atime = Date.now(); store.put(found); } catch {}
                }
                resolve(found);
            };
            r.onerror = () => reject(r.error);
        });
        if (!rec) return null;
        return rec.blob;
    } catch { return null; }
}
/// Pages of a library opened with a library token are not saved here (see memoryStore in prefetch.js).
/// stillWanted is asked right before the write (after the database is open); false skips it.
export async function putPage(key, book, blob, stillWanted = () => true) {
    try {
        const db = await openDB();
        if (!stillWanted()) return;
        await reqP(tx(db, "readwrite").put({ key, book, blob, bytes: blob.size, atime: Date.now() }));
    } catch {}
}
/// Runs work(store) in one readwrite transaction and resolves once it has completed; rejects if it did not.
async function inTransaction(work) {
    const db = await openDB();
    await new Promise((resolve, reject) => {
        const t = db.transaction(STORE, "readwrite");
        t.oncomplete = () => resolve();
        t.onabort = () => reject(t.error);
        t.onerror = () => reject(t.error);
        work(t.objectStore(STORE));
    });
}
/// Removes the marked pages (locked: true). Returns the number removed; rejects if it failed.
export async function purgeLockedPages() {
    let removed = 0;
    await inTransaction((store) => {
        const cur = store.openCursor();
        cur.onsuccess = () => {
            const c = cur.result;
            if (!c) return;
            if (c.value.locked === true) { c.delete(); removed++; }
            c.continue();
        };
    });
    return removed;
}

// Ids of the libraries whose pages are still to be removed: noted before a removal starts and taken
// off when it completes, so one that failed or was cut short is done later (retryPageRemovals).
const PAGE_REMOVALS_KEY = "stacknest.pageRemovals";
function pageRemovals() {
    try {
        const list = JSON.parse(localStorage.getItem(PAGE_REMOVALS_KEY) || "[]");
        return Array.isArray(list) ? list.filter((u) => typeof u === "string") : [];
    } catch { return []; }
}
function setPageRemovals(list) {
    try {
        if (list.length > 0) localStorage.setItem(PAGE_REMOVALS_KEY, JSON.stringify(list));
        else localStorage.removeItem(PAGE_REMOVALS_KEY);
    } catch {}
}

const libraryDeletions = new Map();   // uuid -> how often deleteLibraryPages was called
/// Advances each time the pages of the library are dropped. A page requested before that is not
/// saved after it (prefetch.js compares the count).
export function libraryDeletionCount(uuid) { return libraryDeletions.get(uuid) ?? 0; }
/// Removes every page of one library, marked or not. Rejects if it failed; it is then tried again
/// by retryPageRemovals().
export async function deleteLibraryPages(uuid) {
    const count = libraryDeletionCount(uuid) + 1;
    libraryDeletions.set(uuid, count);
    setPageRemovals([...new Set([...pageRemovals(), uuid])]);
    // Every key of the library starts with "<uuid>|" (cacheKey).
    await inTransaction((store) => store.delete(IDBKeyRange.bound(`${uuid}|`, `${uuid}|\uffff`)));
    // A later call for the same library takes the id off itself.
    if (libraryDeletionCount(uuid) === count) setPageRemovals(pageRemovals().filter((u) => u !== uuid));
}
/// Tries the removals again that did not complete. Never rejects.
export async function retryPageRemovals() {
    await Promise.allSettled(pageRemovals().map((uuid) => deleteLibraryPages(uuid)));
}
/// The cleanup at startup. Each step runs even if the one before it failed. Never rejects.
export async function cleanUpSavedPages() {
    await migrateUnmarkedCacheOnce();
    try { await purgeLockedPages(); } catch {}
    await retryPageRemovals();
}
const PAGE_CACHE_MARKED_KEY = "stacknest.pageCacheMarked";
/// Pages saved before the mark existed cannot be told apart, so the cache is cleared once.
/// Returns true when it cleared (first run), false otherwise. A failed clear is not marked as done,
/// so the next start tries again.
export async function migrateUnmarkedCacheOnce(storage = globalThis.localStorage) {
    try {
        if (storage.getItem(PAGE_CACHE_MARKED_KEY)) return false;
    } catch { return false; }
    try { await clearStore(); } catch { return false; }
    try { storage.setItem(PAGE_CACHE_MARKED_KEY, "1"); } catch {}
    return true;
}
/// Clears every page, and with them the removals still to do. Rejects if it failed.
async function clearStore() {
    await inTransaction((store) => store.clear());
    setPageRemovals([]);
}
export async function totalBytes() {
    try {
        const db = await openDB();
        let sum = 0;
        await new Promise((res) => {
            const cur = tx(db, "readonly").openCursor();
            cur.onsuccess = () => { const c = cur.result; if (!c) return res(); sum += (c.value.bytes || 0); c.continue(); };
            cur.onerror = () => res();
        });
        return sum;
    } catch { return 0; }
}
export async function evictToLimit(limitBytes, protectedKeys = new Set()) {
    try {
        const db = await openDB();
        let total = await totalBytes();
        if (total <= limitBytes) return;
        await new Promise((res) => {
            const store = tx(db, "readwrite");
            const cur = store.index("byAtime").openCursor();
            cur.onsuccess = () => {
                const c = cur.result;
                if (!c || total <= limitBytes) return res();
                const rec = c.value;
                if (!protectedKeys.has(rec.key)) { total -= (rec.bytes || 0); c.delete(); }
                c.continue();
            };
            cur.onerror = () => res();
        });
    } catch {}
}
export async function deleteBook(book) {
    try {
        const db = await openDB();
        await new Promise((res) => {
            const cur = tx(db, "readwrite").index("byBook").openCursor(IDBKeyRange.only(book));
            cur.onsuccess = () => { const c = cur.result; if (!c) return res(); c.delete(); c.continue(); };
            cur.onerror = () => res();
        });
    } catch {}
}
export async function clearAll() {
    try { await clearStore(); } catch {}
}
export async function deletePage(key) {
    try { const db = await openDB(); await reqP(tx(db, "readwrite").delete(key)); } catch {}
}
export const WEB_CACHE_TTL_MS = 7 * 24 * 3600 * 1000;   // 7日固定
const PURGE_INTERVAL_MS = 24 * 3600 * 1000;             // フルスキャンは 1 日 1 回に間引く
const PURGE_TS_KEY = "stacknest_last_purge";
export async function purgeExpired(maxAgeMs = WEB_CACHE_TTL_MS) {
    try {
        // 本を開くたびの全走査を避ける: 前回 purge から 24h 未満ならスキップ（best-effort・localStorage）。
        try {
            const last = Number(localStorage.getItem(PURGE_TS_KEY) || "0");
            if (Date.now() - last < PURGE_INTERVAL_MS) return;
            localStorage.setItem(PURGE_TS_KEY, String(Date.now()));
        } catch {}
        const db = await openDB();
        const cutoff = Date.now() - maxAgeMs;
        await new Promise((res) => {
            const cur = tx(db, "readwrite").index("byAtime").openCursor();
            cur.onsuccess = () => {
                const c = cur.result;
                if (!c) return res();
                if ((c.value.atime || 0) < cutoff) c.delete();
                c.continue();
            };
            cur.onerror = () => res();
        });
    } catch {}
}
