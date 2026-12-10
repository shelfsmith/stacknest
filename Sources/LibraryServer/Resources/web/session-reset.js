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
/// 後始末は通信をしないこと（中で api() が 401 を受けると、走っている片付けの終わりを待って止まる）。
export function registerResetHook(fn) {
    if (typeof fn === "function") hooks.push(fn);
}

/// テスト用: IndexedDB の消去を差し替える。
export function __setClearAllForTesting(fn) { clearAllImpl = fn; }

/// 片付けを行う。例外は外へ出さない。
/// keepDeviceToken: 永続の鍵を残す（ほかのタブで鍵が変わった・消えたのを受けたとき）。
/// 重なった呼び出しは走っている 1 回を共有し、オプションは最初の呼び出しのものが効く
/// （後から来た呼び出しのオプションは無視される）。
/// reload: false で使えるのは、呼び出し側が await の直後に同期で新しい鍵を保存し、
/// すぐに読み直すときだけ。location.replace が hashchange → route() を起こし、
/// 進行中の取得も取り消されないため、読み直さないと古い状態の取得が新しい画面に混ざりうる
/// （進行中の短命の鍵の交換の結果だけは、api.js の後始末が世代を進めて捨てる）。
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
