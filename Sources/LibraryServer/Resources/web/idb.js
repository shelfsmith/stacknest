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
/// locked: the page belongs to a library opened with a library token. Such pages are
/// dropped when leaving the reader, on page hide and at startup (see purgeLockedPages).
/// stillWanted is asked right before the write (after the database is open); false skips it.
export async function putPage(key, book, blob, { locked = false } = {}, stillWanted = () => true) {
    try {
        const db = await openDB();
        if (!stillWanted()) return;
        await reqP(tx(db, "readwrite").put({ key, book, blob, bytes: blob.size, atime: Date.now(), locked: !!locked }));
    } catch {}
}
/// The library uuid of a cacheKey (its first field).
export function uuidOfKey(key) {
    const s = String(key);
    const i = s.indexOf("|");
    return i < 0 ? s : s.slice(0, i);
}
/// Removes marked pages whose library is not kept by keep(uuid). Returns the number removed.
export async function purgeLockedPages(keep) {
    try {
        const db = await openDB();
        let removed = 0;
        await new Promise((res) => {
            const cur = tx(db, "readwrite").openCursor();
            cur.onsuccess = () => {
                const c = cur.result;
                if (!c) return res();
                const rec = c.value;
                if (rec && rec.locked === true && !keep(uuidOfKey(rec.key))) { c.delete(); removed++; }
                c.continue();
            };
            cur.onerror = () => res();
        });
        return removed;
    } catch { return 0; }
}
/// Removes the marked pages of one book (unmarked pages of the book stay).
export async function deleteLockedBook(uuid, bookId) {
    try {
        const db = await openDB();
        await new Promise((res) => {
            const cur = tx(db, "readwrite").index("byBook").openCursor(IDBKeyRange.only(`${uuid}|${bookId}`));
            cur.onsuccess = () => {
                const c = cur.result;
                if (!c) return res();
                if (c.value && c.value.locked === true) c.delete();
                c.continue();
            };
            cur.onerror = () => res();
        });
    } catch {}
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
/// Clears every page and resolves once the transaction has completed; rejects if it did not.
async function clearStore() {
    const db = await openDB();
    await new Promise((resolve, reject) => {
        const t = db.transaction(STORE, "readwrite");
        t.oncomplete = () => resolve();
        t.onabort = () => reject(t.error);
        t.onerror = () => reject(t.error);
        t.objectStore(STORE).clear();
    });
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
    try { const db = await openDB(); await reqP(tx(db, "readwrite").clear()); } catch {}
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
