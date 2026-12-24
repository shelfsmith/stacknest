// SPDX-License-Identifier: MIT
import { cacheKey, getPage, putPage, evictToLimit, deletePage, libraryDeletionCount } from "./idb.js";
import { registerResetHook } from "./session-reset.js";

const CONCURRENCY = 3;

// Engines that have not been stopped yet; a session reset stops them all.
const liveEngines = new Set();
registerResetHook(() => { for (const engine of [...liveEngines]) engine.stop(); });

// Where the engine keeps pages (ctx.store):
//   get(key) -> Blob | null            put(key, book, blob, stillWanted, keep)   stillWanted() false skips the
//                                      write; keep(): keys not to push out, most important first (memory only)
//   delete(key)                        trim(limitBytes, activeWindow)      activeWindow: keys to keep
//   clear()                            called by stop() and when the library turns out to be locked

/// Pages saved in IndexedDB. They outlive the reader, so clear() leaves them.
export const idbStore = {
    get: getPage,
    put: putPage,
    delete: deletePage,
    trim: evictToLimit,
    async clear() {},
};

const ASKED_PAGES = 6;   // the pages in view and on either side of it while dragging, two each in a spread
/// The most pages kept in memory: the current page and the 14 prefetched around it, the pages asked for
/// last and those being prefetched, each in both sizes.
export const MEMORY_PAGE_LIMIT = 2 * (15 + ASKED_PAGES + CONCURRENCY);

/// Pages kept only while the reader is open (libraries opened with a library token).
/// put() drops the oldest pages above MEMORY_PAGE_LIMIT. trim() drops everything outside activeWindow;
/// its size limit is not used.
export function memoryStore() {
    const pages = new Map();
    return {
        async get(key) { return pages.get(key) ?? null; },
        async put(key, _book, blob, stillWanted = () => true, keep = () => []) {
            if (!stillWanted()) return;
            pages.delete(key);   // a page saved again counts as new
            pages.set(key, blob);
            if (pages.size <= MEMORY_PAGE_LIMIT) return;
            const kept = new Set([key, ...keep()].slice(0, MEMORY_PAGE_LIMIT));
            for (const old of [...pages.keys()]) {
                if (pages.size <= MEMORY_PAGE_LIMIT) break;
                if (!kept.has(old)) pages.delete(old);
            }
        },
        async delete(key) { pages.delete(key); },
        async trim(_limitBytes, activeWindow) {
            for (const key of [...pages.keys()]) if (!activeWindow.has(key)) pages.delete(key);
        },
        async clear() { pages.clear(); },
    };
}

export class PrefetchEngine {
    /// ctx: { uuid, bookId, pageCount, maxw, book, version, tier3Enabled, cacheLimitBytes, locked, store,
    ///        fetchPageBlob(uuid, bookId, apiIndex, maxw, signal, version)
    ///            -> Promise<{ blob, noStore }> }
    /// review follow-up Finding 1: fetchPageBlob の戻り値は `Blob` 単体ではなく
    /// `{ blob, noStore }`。`noStore`（サーバの `Cache-Control: no-store` ＝ ?v= が現在版と
    /// 食い違う）が true のときは、そのバイトを呼び出し元へ返す（表示には使う）が
    /// `store.put` は必ずスキップする ―― でないと relink 直後に届いた「別版のバイト」が
    /// IndexedDB の旧版キーの下に固定され、後で元の版へ relink し戻ったときにキーがヒットして
    /// 誤ったページが（7日 purge まで）表示され続ける（サーバ側 no-store が防ごうとしている
    /// core の再発）。
    /// version: manifest.etag（正規化済み・G4d 層2）。relink 等で本体が差し替わると変わり、
    /// 旧版キーとは別キーになるため IndexedDB 上の旧ページを誤って再利用しない。
    /// locked: true when the library was opened with a library token. Use a memoryStore() then: only the
    /// pages near the current one are kept, and tier3Enabled is ignored.
    /// store: idbStore (default) or memoryStore().
    constructor(ctx) {
        this.ctx = ctx;
        this._store = ctx.store ?? idbStore;
        this.current = 0;
        this.skipStride = 10;
        this.inFlight = new Map();   // apiIndex -> { promise, controller, tier }
        this.stopped = false;
        this._refused = false;       // the library is locked: no prefetching until a page can be read again
        this.activeWindow = new Set();
        this._queue = [];
        this._near = [];             // the current page and the pages to prefetch around it
        this._asked = [];            // the pages the reader asked for last, newest first
        liveEngines.add(this);
    }

    stop() {
        this.stopped = true;
        liveEngines.delete(this);
        this.dropRequests();
        this._store.clear();
    }

    /// Aborts the running requests and forgets them, so that the next request for a page is a new one.
    dropRequests() {
        for (const { controller } of this.inFlight.values()) controller.abort();
        this.inFlight.clear();
    }

    setCurrentPage(apiIndex) {
        this.current = apiIndex;
        this._recompute();
        if (this.ctx.locked) {
            this._store.trim(this.ctx.cacheLimitBytes,
                             new Set(this._bothSizes([...this._near, ...this.inFlight.keys()])));
        }
        this._pump();
    }

    _key(apiIndex, maxw = this.ctx.maxw) {
        return cacheKey(this.ctx.uuid, this.ctx.bookId, apiIndex, maxw, this.ctx.version);
    }

    _bothSizes(pages) { return [...new Set(pages)].flatMap((i) => [this._key(i), this._key(i, null)]); }

    /// Keys not to push out of memory. Slider moves can leave any number of requests running, so those come last.
    _keysToKeep() { return this._bothSizes([...this._asked, ...this._near, ...this.inFlight.keys()]); }

    async requestPage(apiIndex, bypass = false) {
        const key = this._key(apiIndex);
        this._asked = [apiIndex, ...this._asked.filter((i) => i !== apiIndex)].slice(0, ASKED_PAGES);
        if (bypass) {
            await this._store.delete(key);
        } else {
            const cached = await this._store.get(key);
            if (cached) return cached;
        }
        try {
            return await this._fetch(apiIndex, 0);
        } catch (e) {
            // tier3 abort の巻き添えになった場合は 1 回だけリトライ
            if (e && e.name === "AbortError" && !this.stopped) {
                if (!bypass) { const again = await this._store.get(key); if (again) return again; }
                return this._fetch(apiIndex, 0); // inFlight は finally で削除済み
            }
            throw e;
        }
    }

    async requestFullResolution(apiIndex) {
        const key = this._key(apiIndex, null);
        const cached = await this._store.get(key);
        if (cached) return cached;
        return (await this._fetchAndSave(key, apiIndex, undefined, undefined)).blob;
    }

    /// Fetches one page and saves it, unless the reply says not to or it is no longer wanted.
    /// Returns { blob, saved }.
    async _fetchAndSave(key, apiIndex, maxw, signal) {
        const { uuid, bookId, version, book } = this.ctx;
        const deletions = libraryDeletionCount(uuid);
        const afterRefusal = this._refused;
        let reply;
        try {
            // HTTP キャッシュ追随修正: version を渡し忘れると、この経路だけ URL がバージョンレスの
            // ままになり「半分だけ版管理された」状態（本 bug の再発パターン）になる。
            reply = await this.ctx.fetchPageBlob(uuid, bookId, apiIndex, maxw, signal, version);
        } catch (e) {
            if (e?.locked) this._stopPrefetching();
            throw e;
        }
        // A page asked for after the refusal could be read: the library is open again.
        if (afterRefusal && deletions === libraryDeletionCount(uuid)) this._refused = false;
        // review follow-up Finding 1: no-store（版食い違い）応答は保存しない。
        // stop() の後や、書庫のページを捨てた後に届いた応答も保存しない（片付けの後に書き戻さないため）。
        const wanted = () => !this.stopped && !this._refused && deletions === libraryDeletionCount(uuid);
        const saved = !reply.noStore && wanted();
        if (saved) await this._store.put(key, book, reply.blob, wanted, () => this._keysToKeep());
        return { blob: reply.blob, saved };
    }

    /// The library is locked: keep nothing in memory and prefetch no more. The reader stays as it is;
    /// the next page it asks for is refused as well, and that takes it to the unlock screen.
    _stopPrefetching() {
        this._refused = true;
        this._queue = [];
        this._store.clear();
    }

    _recompute() {
        const n = this.ctx.pageCount, cur = this.current;
        const order = [];
        const push = (i) => { if (i >= 0 && i < n && !order.includes(i)) order.push(i); };
        for (let d = 1; d <= 6; d++) push(cur + d);
        for (let d = 1; d <= 2; d++) push(cur - d);
        const fwd = cur + this.skipStride, back = cur - this.skipStride;
        push(fwd); push(fwd + 1); push(fwd - 1); push(back); push(back + 1); push(back - 1);
        if (this.ctx.tier3Enabled && !this.ctx.locked) {
            for (let d = 1; d < n; d++) { push(cur + d); push(cur - d); }
        }
        this._queue = order;
        this._near = [cur, ...order];
        this.activeWindow = new Set();
        for (let d = -2; d <= 6; d++) {
            const i = cur + d;
            if (i >= 0 && i < n) this.activeWindow.add(this._key(i));
        }
        const keep = new Set(this._queue.slice(0, 8));
        for (const [idx, h] of this.inFlight) {
            if (h.tier >= 3 && !keep.has(idx)) { h.controller.abort(); this.inFlight.delete(idx); }
        }
    }

    async _pump() {
        if (this.stopped || this._refused) return;
        while (this.inFlight.size < CONCURRENCY && this._queue.length > 0) {
            const idx = this._queue.shift();
            const hit = await this._store.get(this._key(idx));
            // stop() or a refusal may have come while the lookup was pending.
            if (this.stopped || this._refused) return;
            if (hit) continue;
            if (this.inFlight.has(idx)) continue;
            this._fetch(idx, this._queue.length === 0 ? 3 : 1).catch(() => {});
        }
    }

    async _fetch(apiIndex, tier) {
        // 二重 fetch ガード: 同一 apiIndex がすでに in-flight なら既存 promise を返す。
        // 新要求の tier がより高優先（値が小さい）なら tier を引き下げ → _recompute の abort 対象から外す。
        const existing = this.inFlight.get(apiIndex);
        if (existing) {
            if (tier < existing.tier) existing.tier = tier;
            return existing.promise;
        }
        // stop() 後のフェッチは即拒否
        if (this.stopped) return Promise.reject(new Error("stopped"));

        const controller = new AbortController();
        const promise = (async () => {
            try {
                const { blob, saved } = await this._fetchAndSave(
                    this._key(apiIndex), apiIndex, this.ctx.maxw, controller.signal);
                // Pages in memory are dropped when the current page changes (setCurrentPage) or above
                // the store's own limit.
                if (saved && !this.ctx.locked) {
                    await this._store.trim(this.ctx.cacheLimitBytes, this.activeWindow);
                }
                return blob;
            } finally {
                // After dropRequests() the entry may belong to a newer request.
                if (this.inFlight.get(apiIndex)?.controller === controller) this.inFlight.delete(apiIndex);
                this._pump();
            }
        })();
        this.inFlight.set(apiIndex, { promise, controller, tier });
        return promise;
    }
}
