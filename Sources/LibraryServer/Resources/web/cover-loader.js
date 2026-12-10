// SPDX-License-Identifier: MIT
// 表紙の読み込み。表紙は api() 経由の fetch（Authorization・X-Library-Token のヘッダ）で取り、
// blob: の URL を <img> に入れる。blob: の URL はメモリのキャッシュ（CoverCache）が持ち、
// 再描画では返さない（画面の移り変わりで動いている古い画面の表紙を消さないため）。
// 画面の近くに来た表紙だけを取り、同時の取得は concurrency 本まで。

import { fetchCoverBlob } from "./api.js";

/// 表紙の blob: の URL の LRU キャッシュ。件数かバイト数の上限を超えたら古いものから返す。
export class CoverCache {
    constructor({
        maxEntries = 500,
        maxBytes = 64 * 1024 * 1024,
        createURL = (blob) => URL.createObjectURL(blob),
        revokeURL = (url) => URL.revokeObjectURL(url),
    } = {}) {
        this.maxEntries = maxEntries;
        this.maxBytes = maxBytes;
        this.createURL = createURL;
        this.revokeURL = revokeURL;
        this.entries = new Map();   // key -> { url, size }; insertion order = LRU order
        this.bytes = 0;
    }

    /// キー（書庫・本・幅・版）。書庫が違えば同じ id でも別の枠。
    key(uuid, bookId, maxw, version) {
        return JSON.stringify([String(uuid), String(bookId), String(maxw ?? ""), String(version ?? "")]);
    }

    /// あれば blob: の URL を返し、新しい方へ動かす。無ければ null。
    get(key) {
        const entry = this.entries.get(key);
        if (!entry) return null;
        this.entries.delete(key);
        this.entries.set(key, entry);
        return entry.url;
    }

    /// blob を入れて blob: の URL を返す。同じキーが既にあれば今の URL を返す（使っている URL を返さない）。
    put(key, blob) {
        const existing = this.get(key);
        if (existing) return existing;
        const url = this.createURL(blob);
        const size = Math.max(0, Number(blob && blob.size) || 0);
        this.entries.set(key, { url, size });
        this.bytes += size;
        this.evict(key);
        return url;
    }

    /// 上限を超えた分を古いものから返す（今入れたものは残す）。
    evict(keepKey) {
        for (const [k, entry] of this.entries) {
            if (this.entries.size <= this.maxEntries && this.bytes <= this.maxBytes) break;
            if (k === keepKey) continue;
            this.entries.delete(k);
            this.bytes -= entry.size;
            try { this.revokeURL(entry.url); } catch { /* ignore */ }
        }
    }

    /// 全部の URL を返して空にする（セッションの片付け）。
    clear() {
        for (const entry of this.entries.values()) {
            try { this.revokeURL(entry.url); } catch { /* ignore */ }
        }
        this.entries.clear();
        this.bytes = 0;
    }
}

let requestSeq = 0;

/// 既定の observe: IntersectionObserver で画面の近く（上下 600px）に来たかを知らせる。
/// 使えない環境ではすぐに「近い」とみなす。戻り値は観察をやめる関数。
function defaultObserver() {
    if (typeof IntersectionObserver !== "function") {
        return (img, cb) => { cb(true); return () => {}; };
    }
    const callbacks = new Map();
    let io = null;
    return (img, cb) => {
        if (!io) {
            io = new IntersectionObserver((entries) => {
                for (const e of entries) callbacks.get(e.target)?.(e.isIntersecting);
            }, { rootMargin: "600px 0px" });
        }
        callbacks.set(img, cb);
        io.observe(img);
        return () => {
            if (callbacks.get(img) === cb) {
                callbacks.delete(img);
                io.unobserve(img);
            }
        };
    };
}

/// 表紙の <img> に blob: の URL を入れる。
export class CoverLoader {
    constructor({ cache, fetchCover = fetchCoverBlob, concurrency = 4, observe } = {}) {
        this.cache = cache;
        this.fetchCover = fetchCover;
        this.concurrency = concurrency;
        this.observe = observe || defaultObserver();
        this.queue = [];             // near the viewport, waiting for a slot
        this.active = new Set();     // fetching
        this.live = new Set();       // every request not yet finished or cancelled
        this.byImg = new WeakMap();  // img -> its current request
    }

    /// img に表紙を割り当てる。キャッシュにあれば同期で src を入れて onReady(img)。
    /// 無ければ画面の近くに来たときに取りに行き、取れたら src を入れて onReady(img)。
    /// keep: true の依頼は cancelAll() では止めない（cancelAll({ all: true }) で止まる）。
    attach(img, { uuid, bookId, maxw, version, onReady, keep = false }) {
        const id = ++requestSeq;
        img.dataset.coverReq = String(id);
        const prev = this.byImg.get(img);
        if (prev) { this.drop(prev); this.pump(); }

        const key = this.cache.key(uuid, bookId, maxw, version);
        const hit = this.cache.get(key);
        if (hit) {
            img.src = hit;
            if (onReady) onReady(img);
            return;
        }
        const req = {
            id, img, key, uuid, bookId, maxw, version, onReady, keep,
            state: "waiting", controller: null, unobserve: null,
        };
        this.byImg.set(img, req);
        this.live.add(req);
        req.unobserve = this.observe(img, (near) => {
            if (near) this.enqueue(req); else this.dequeue(req);
        });
        // The observer may have fired synchronously and finished the request already.
        if (req.state === "done") this.release(req);
    }

    /// 列を捨て、進行中の取得を止める（キャッシュは残す）。all: true なら keep の依頼も止める。
    cancelAll({ all = false } = {}) {
        for (const req of [...this.live]) {
            if (req.keep && !all) continue;
            this.drop(req);
        }
        this.pump();
    }

    /// img の依頼を外す（取得中なら止め、観察もやめる）。keep の依頼にも効く。依頼の無い img は何もしない。
    detach(img) {
        const req = this.byImg.get(img);
        if (!req) return;
        this.drop(req);
        this.pump();
    }

    enqueue(req) {
        if (req.state !== "waiting") return;
        req.state = "queued";
        this.queue.push(req);
        this.pump();
    }

    dequeue(req) {
        if (req.state !== "queued") return;
        req.state = "waiting";
        const i = this.queue.indexOf(req);
        if (i >= 0) this.queue.splice(i, 1);
    }

    pump() {
        while (this.active.size < this.concurrency && this.queue.length > 0) {
            this.start(this.queue.shift());
        }
    }

    isCurrent(req) {
        return req.state === "loading" && req.img.dataset.coverReq === String(req.id);
    }

    start(req) {
        // Another request may have filled the cache while this one waited.
        const hit = this.cache.get(req.key);
        if (hit) {
            this.show(req, hit);
            this.finish(req);
            return;
        }
        req.state = "loading";
        req.controller = new AbortController();
        this.active.add(req);
        let p;
        try {
            p = Promise.resolve(this.fetchCover(req.uuid, req.bookId,
                { maxw: req.maxw, version: req.version, signal: req.controller.signal }));
        } catch (e) {
            p = Promise.reject(e);
        }
        p.then((result) => {
            if (!this.isCurrent(req) || !result || !result.blob) return;
            let url;
            if (result.noStore) {
                // Not cached: give the URL back once the image has loaded (or failed).
                url = this.cache.createURL(result.blob);
                const revoke = () => {
                    req.img.removeEventListener("load", revoke);
                    req.img.removeEventListener("error", revoke);
                    try { this.cache.revokeURL(url); } catch { /* ignore */ }
                };
                req.img.addEventListener("load", revoke);
                req.img.addEventListener("error", revoke);
            } else {
                url = this.cache.put(req.key, result.blob);
            }
            this.show(req, url);
        }, () => {
            // 403, network failure, 401 (api() already reset the session) or abort: leave the frame empty.
        }).finally(() => {
            if (this.active.delete(req)) {
                if (req.state === "loading") this.finish(req);
                this.pump();
            }
        });
    }

    show(req, url) {
        req.img.src = url;
        if (req.onReady) {
            try { req.onReady(req.img); } catch (e) { console.warn("cover onReady failed", e); }
        }
    }

    finish(req) {
        req.state = "done";
        this.release(req);
    }

    release(req) {
        if (req.unobserve) { req.unobserve(); req.unobserve = null; }
        this.live.delete(req);
        if (this.byImg.get(req.img) === req) this.byImg.delete(req.img);
    }

    drop(req) {
        if (req.state === "queued") this.dequeue(req);
        if (req.controller) { try { req.controller.abort(); } catch { /* ignore */ } }
        this.active.delete(req);
        req.state = "cancelled";
        this.release(req);
    }
}
