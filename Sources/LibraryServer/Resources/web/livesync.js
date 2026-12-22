// SPDX-License-Identifier: MIT
// G8b: リモート即時同期（Web）。EventSource で /api/v1/events を購読し、現在開いている
// ライブラリの変更を検知したら onReload（内部で ~250ms デバウンス）を呼ぶ。
// EventSource は Authorization ヘッダを付けられないため ?token= クエリで認証する。
import { ensureSessionToken, invalidateSessionToken } from "./api.js";
import { registerResetHook } from "./session-reset.js";

const EVENT_NAMES = ["bookChanged", "structureChanged", "settingsChanged"];
const DEBOUNCE_MS = 250;
/// 短命の鍵が取れなかった・接続が開かずに閉じたとき、次に試すまでの間隔（タブが見えたときはこれを待たない）。
export const LIVE_SYNC_RETRY_MS = 30_000;

let es = null;
let curUuid = null;
let firstOpen = true;
let handlers = { onReload: () => {}, onAuthLost: () => {} };
let reloadTimer = null;
// 接続の試みごとに進む番号。stopLiveSync・張り直しで進み、古い試みの交換の結果を捨てる。
let attempt = 0;
let cancelRetry = null;

// バースト（ホストの一括編集＝多数のイベント）を ~250ms 窓で 1 回の反映に集約する。
function scheduleReload() {
    if (reloadTimer) clearTimeout(reloadTimer);
    reloadTimer = setTimeout(() => { reloadTimer = null; handlers.onReload(); }, DEBOUNCE_MS);
}

function clearRetry() {
    if (cancelRetry) { cancelRetry(); cancelRetry = null; }
}

/// 一定の間隔の後か、タブが見えたときの早い方で fn を 1 回呼ぶ。取り消す関数を返す。
/// タブが隠れている間は間隔のタイマーを置かず、見えたときだけ呼ぶ（裏のタブで要求を繰り返さない）。
export function retryLater(fn) {
    let timer = null;
    let listener = null;
    const cancel = () => {
        if (timer) { clearTimeout(timer); timer = null; }
        if (listener) {
            try { document.removeEventListener("visibilitychange", listener); } catch {}
            listener = null;
        }
    };
    const fire = () => { cancel(); fn(); };
    const hasDocument = typeof document !== "undefined" && typeof document.addEventListener === "function";
    if (!hasDocument || document.visibilityState !== "hidden") timer = setTimeout(fire, LIVE_SYNC_RETRY_MS);
    if (hasDocument) {
        listener = () => { if (document.visibilityState === "visible") fire(); };
        document.addEventListener("visibilitychange", listener);
    }
    return cancel;
}

/// 短命の鍵が取れなかった・接続が一度も開かずに閉じたときの再試行（retryLater）。
/// 同じ試み（stopLiveSync・別の書庫への切り替えが起きていない）のときだけ張る。
function scheduleRetry(uuid, myAttempt) {
    clearRetry();
    cancelRetry = retryLater(() => {
        cancelRetry = null;
        if (myAttempt !== attempt || curUuid !== uuid || es) return;
        // 描画より後に張る接続なので、開いたときに間の変更を読み直す（onopen の取りこぼし回収）。
        firstOpen = false;
        open(uuid, ++attempt);
    });
}

/// 指定ライブラリの購読を開始する。既に同一 uuid で接続中なら handlers 更新のみ（張り替えない）。
///
/// G23 (#9/#10): クエリに載せるトークンを短命セッショントークンにするため async 化した。
/// 呼び出し側は await 不要（fire-and-forget で従来どおり使える）。
export async function startLiveSync(uuid, h) {
    handlers = h;
    if (es && curUuid === uuid) return;
    stopLiveSync();
    curUuid = uuid;
    firstOpen = true;
    await open(uuid, ++attempt);
}

async function open(uuid, myAttempt) {
    // URL に載せるのは短命の鍵だけ。取れなければ張らずに後で試す（onAuthLost は呼ばない。
    // 呼ぶと route() → 再描画 → startLiveSync → 交換の失敗、と繰り返すため）。
    const token = await ensureSessionToken();
    // await 中に stopLiveSync()／別ライブラリへの切り替え・張り直しが起きていたら、この接続は張らない。
    if (myAttempt !== attempt || curUuid !== uuid) return;
    if (!token) {
        scheduleRetry(uuid, myAttempt);
        return;
    }
    const source = new EventSource(`/api/v1/events?token=${encodeURIComponent(token)}`);
    es = source;
    // この接続が一度でも開いたか。firstOpen は「読み直しが要るか」なので、再試行の接続では使えない。
    let opened = false;
    for (const name of EVENT_NAMES) {
        source.addEventListener(name, (ev) => {
            let d;
            try { d = JSON.parse(ev.data); } catch { return; }
            if (d && d.library === curUuid) scheduleReload();
        });
    }
    source.onopen = () => {
        opened = true;
        // 初回はビュー初期ロード済みなのでスキップ。2 回目以降（再接続）は取りこぼし回収。
        if (firstOpen) { firstOpen = false; return; }
        scheduleReload();
    };
    source.onerror = () => {
        // CONNECTING = ブラウザが自動再接続中（切断・サーバが流れを終えた）→ 放置。開き直すと onopen が読み直す。
        if (es !== source || source.readyState !== EventSource.CLOSED) return;
        // 一度も開かずに CLOSED = 混雑の 503・鍵の 401 など。ここで描き直すと、描き直し → 交換 → 接続を
        // 間を置かずに繰り返すので、後で試す。鍵の失効は、ほかの要求の 401 で分かる。
        if (!opened) {
            source.close();
            es = null;
            invalidateSessionToken();
            scheduleRetry(uuid, myAttempt);
            return;
        }
        // 開いた後の CLOSED = 張り直しが非2xx（grant 失効／サーバ再起動／混雑）→ 復旧経路へ。
        // 描き直しが張る次の接続も断られたら、上の「一度も開かずに」に入る（描き直しは 1 回で止まる）。
        // ★先に stopLiveSync() で stale な es を破棄してから onAuthLost() を呼ぶ。こうすると:
        //   ・真の認証失効: onAuthLost→route()→再取得 401→api() が #/pair へ（従来どおり）。
        //   ・非認証の恒久 fail（例: サーバ再起動中に再接続が非2xx）: route()→再取得 200→
        //     startLiveSync が es=null を見て新規接続を張り直す。破棄せず onAuthLost を
        //     呼ぶと、stale es が残り idempotent guard（同一 uuid で return）に阻まれ再購読が
        //     スキップされ「ライブ同期が無音で死ぬ」ため、必ず先に破棄する。
        const cb = handlers.onAuthLost;
        stopLiveSync();
        // G23 (#9/#10): 恒久 fail の原因が短命トークンの期限切れである可能性があるため捨てる。
        // 次回の startLiveSync が再交換する（取れなければ張らずに後で試す）。
        invalidateSessionToken();
        cb();
    };
}

/// 購読を停止する（ビュー離脱時・片付け）。保留中のデバウンスと再試行（タイマー・visibilitychange）もクリア。
export function stopLiveSync() {
    attempt += 1;
    clearRetry();
    if (reloadTimer) { clearTimeout(reloadTimer); reloadTimer = null; }
    if (es) { es.close(); es = null; }
    curUuid = null;
    firstOpen = true;
}

registerResetHook(stopLiveSync);
