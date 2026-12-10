// SPDX-License-Identifier: MIT
// この端末のセッションの片付け（ペアリングの解除・401・ほかのタブでの鍵の変化で共通）。
// 消すもの: 永続の鍵（localStorage の stacknest.token）・短命の鍵（メモリ）・書庫の鍵
// （sessionStorage の stacknest.libtoken.*）・IndexedDB のページのキャッシュ。
// 表示の設定（並び・倍率など）は消さない。
// api.js・livesync.js・prefetch.js はこのモジュールを import して後始末を登録する
// （このモジュールからそれらを import すると循環になるため、逆向きにしない）。
import { clearAll as idbClearAll } from "./idb.js";

const DEVICE_TOKEN_KEY = "stacknest.token";
const LIB_TOKEN_PREFIX = "stacknest.libtoken.";

const hooks = [];
let clearAllImpl = idbClearAll;
let running = null;

/// 片付けのときに呼ぶ後始末を登録する（ライブ同期の停止・先読みの停止・短命の鍵の破棄など）。
export function registerResetHook(fn) {
    if (typeof fn === "function") hooks.push(fn);
}

/// テスト用: IndexedDB の消去を差し替える。
export function __setClearAllForTesting(fn) { clearAllImpl = fn; }

/// 片付けを行う。同時に呼ばれたら 1 回にまとめる。例外は外へ出さない。
/// keepDeviceToken: 永続の鍵を残す（ほかのタブで鍵が変わった・消えたのを受けたとき）。
export function resetSession(options = {}) {
    if (!running) {
        running = runReset(options).finally(() => { running = null; });
    }
    return running;
}

async function runReset({ reload = true, navigate = "#/pair", keepDeviceToken = false } = {}) {
    for (const fn of hooks.slice()) {
        try { await fn(); } catch (e) { console.warn("reset hook failed", e); }
    }
    if (!keepDeviceToken) {
        try { localStorage.removeItem(DEVICE_TOKEN_KEY); } catch {}
    }
    try {
        // Collect first: removing while iterating by index would skip keys.
        const keys = [];
        for (let i = 0; i < sessionStorage.length; i++) {
            const k = sessionStorage.key(i);
            if (k && k.startsWith(LIB_TOKEN_PREFIX)) keys.push(k);
        }
        for (const k of keys) sessionStorage.removeItem(k);
    } catch {}
    try { await clearAllImpl(); } catch {}
    try { location.replace(navigate); } catch {}
    if (reload) {
        try { location.reload(); } catch {}
    }
}

/// ほかのタブで永続の鍵が消えた・変わったら、このタブの書庫の鍵・短命の鍵・キャッシュを
/// 片付けて読み直す（永続の鍵はほかのタブが書いたものなので触らない）。
export function watchOtherTabs(win = window) {
    win.addEventListener("storage", (ev) => {
        if (!ev || ev.key !== DEVICE_TOKEN_KEY || ev.oldValue === ev.newValue) return;
        return resetSession({
            keepDeviceToken: true,
            reload: true,
            navigate: ev.newValue ? "#/libraries" : "#/pair",
        });
    });
}
