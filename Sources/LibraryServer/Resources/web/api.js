// SPDX-License-Identifier: MIT
// 認証付き fetch ラッパ。401→再ペアリング、施錠の印のある 403→呼び出し側が unlock フローへ。
// デバイストークンは localStorage（端末永続）、ライブラリトークンは sessionStorage（タブ寿命）。

import { LANG, t } from "./i18n.js";
import { deleteLibraryPages, retryPageRemovals } from "./idb.js";
import { registerResetHook, resetSession } from "./session-reset.js";

const TOKEN_KEY = "stacknest.token";

export function deviceToken() { return localStorage.getItem(TOKEN_KEY); }
export function saveDeviceToken(t) { localStorage.setItem(TOKEN_KEY, t); }
export function clearDeviceToken() { localStorage.removeItem(TOKEN_KEY); }
export function hasDeviceToken() {
    const t = deviceToken();
    return typeof t === "string" && t.length > 0;
}

// G23 (#9/#10): URL クエリに載せる用の短命セッショントークン。
// EventSource はカスタムヘッダを送れないため認証情報を URL に置かざるを得ないが、
// 永続トークンを載せるとブラウザ履歴やプロキシログに残る。メモリのみで保持し永続化しない。
// （表紙はヘッダ付きの fetch で取るので、これを使わない。fetchCoverBlob）
let sessionTokenValue = null;
let sessionTokenPromise = null;
// 手元の鍵を使ってよい時刻の終わり（ミリ秒）。サーバが期限を返さなければ数えない（Infinity）。
let sessionTokenUsableUntil = Infinity;
// サーバの期限より手前で替える長さ。交換と接続の間に切れるのを避ける。
const SESSION_EXPIRY_MARGIN_MS = 60_000;
let now = Date.now;
/// テスト用: 時刻を差し替える（引数なしで元に戻す）。
export function __setNowForTesting(fn = Date.now) { now = fn; }

/// 交換を頼んだ時刻と応答の expiresIn（秒）から、鍵を使ってよい時刻の終わりを求める。
/// 期限が短いときも、手前の分は半分までにする（受け取った直後に使えなくなり、交換を繰り返さないため）。
function usableUntil(requestedAt, expiresIn) {
    if (typeof expiresIn !== "number" || !Number.isFinite(expiresIn) || expiresIn <= 0) return Infinity;
    const ms = expiresIn * 1000;
    return requestedAt + ms - Math.min(SESSION_EXPIRY_MARGIN_MS, ms / 2);
}
// invalidateSessionToken で進む世代。交換の途中で世代が変わったら、その交換の結果は捨てる。
let sessionGeneration = 0;

/// 現在保持している短命トークン（未取得なら null）。URL 組み立て前に ensureSessionToken() を待つこと。
export function currentSessionToken() { return sessionTokenValue; }

async function exchangeSessionToken(generation) {
    const requestedAt = now();
    try {
        const res = await fetch("/api/v1/session", {
            method: "POST",
            headers: { Authorization: `Bearer ${deviceToken() || ""}` },
        });
        if (!res.ok) return null;
        const body = await res.json();
        if (generation !== sessionGeneration) return null;
        sessionTokenValue = body.sessionToken || null;
        sessionTokenUsableUntil = usableUntil(requestedAt, body.expiresIn);
        return sessionTokenValue;
    } catch {
        return null;   // 取得失敗時は呼び出し側が従来どおり動けるよう null を返す
    }
}

/// 短命トークンを取得する。期限が近い・過ぎた鍵は捨てて交換し直す。同時呼び出しは 1 本の交換にまとめる。
export async function ensureSessionToken() {
    if (sessionTokenValue && now() >= sessionTokenUsableUntil) sessionTokenValue = null;
    if (sessionTokenValue) return sessionTokenValue;
    if (!sessionTokenPromise) {
        const p = exchangeSessionToken(sessionGeneration).finally(() => {
            if (sessionTokenPromise === p) sessionTokenPromise = null;
        });
        sessionTokenPromise = p;
    }
    return sessionTokenPromise;
}

/// 期限切れ（401）・片付けのときに捨てて次回再取得させる。進行中の交換の結果も捨てる。
export function invalidateSessionToken() {
    sessionTokenValue = null;
    sessionTokenPromise = null;
    sessionGeneration += 1;
}
registerResetHook(invalidateSessionToken);

export function libToken(uuid) { return sessionStorage.getItem(`stacknest.libtoken.${uuid}`); }
export function saveLibToken(uuid, t) { sessionStorage.setItem(`stacknest.libtoken.${uuid}`, t); }

// 施錠の印のある 403 を受けた書庫（このタブの間だけ覚える）。
const lockedLibraries = new Set();
registerResetHook(() => lockedLibraries.clear());
/// ページと表紙の要求でブラウザの HTTP キャッシュを使わない書庫か。鍵がある書庫と、施錠の印のある 403 を受けた書庫。
function bypassesHTTPCache(uuid) { return !!libToken(uuid) || lockedLibraries.has(uuid); }

/// 401 はセッションを片付けてペアリング画面へ飛ばす際に投げる番兵エラー。
export class UnauthorizedError extends Error {
    constructor() { super("unauthorized"); this.name = "UnauthorizedError"; }
}
/// ネットワーク到達不能（サーバ停止等）。呼び出し側でトースト + 再試行に使う。
export class NetworkError extends Error {
    constructor(cause) { super("network"); this.name = "NetworkError"; this.cause = cause; }
}

/// 施錠による 403 か（サーバは施錠のときだけ `X-Library-Locked: 1` を付ける）。
/// 権限の不足など、ほかの理由の 403 は false。
export function isLockedResponse(res) {
    return res.status === 403 && res.headers?.get("X-Library-Locked") === "1";
}

/// Removes the saved pages of a library. A failure is noted by deleteLibraryPages and tried again later.
function dropPages(uuid) { return deleteLibraryPages(uuid).catch(() => {}); }

/// 認証付き fetch。`/api/v1` を自動付与し Bearer / X-Library-Token を載せる。
/// 401 は UnauthorizedError、fetch 自体の失敗は NetworkError を投げる（signal による中断は AbortError のまま）。
/// 403 は Response をそのまま返す（施錠かどうかは isLockedResponse、Error なら locked で見る）。施錠の印
/// （`X-Library-Locked: 1`）が付いていれば、使えなくなった書庫の鍵とその書庫の保存済みのページを先に全部捨てる。
/// G55: `Accept-Language` に画面の言語（i18n.js の LANG）を載せ、`?lang=` で上書きしたときも
/// サーバのエラー文が画面と同じ言語になるようにする（呼び出し側が明示したものは優先）。
export async function api(path, { libraryUUID, ...options } = {}) {
    const sentToken = deviceToken() || "";
    const headers = { "Accept-Language": LANG, ...(options.headers || {}), Authorization: `Bearer ${sentToken}` };
    const sentLibToken = libraryUUID ? libToken(libraryUUID) : null;
    if (sentLibToken) headers["X-Library-Token"] = sentLibToken;
    let res;
    try {
        // Writes must stay default-mode fetch so the browser sends the page's real Origin (web-tests/writerequestmode).
        res = await fetch(`/api/v1${path}`, { ...options, headers });
    } catch (e) {
        // Cancelled by the caller: not a network failure (the reader tells the two apart).
        if (options.signal?.aborted) throw e;
        throw new NetworkError(e);
    }
    if (res.status === 401) {
        // Only 401 resets the session; network failures and 5xx keep the tokens and the cache.
        // If the device token changed while the request was in flight, the 401 is about the
        // old token: keep the new one and only clear this tab's session data.
        const tokenChanged = (deviceToken() || "") !== sentToken;
        await resetSession(tokenChanged
            ? { keepDeviceToken: true, navigate: "#/libraries" }
            : {});
        throw new UnauthorizedError();
    }
    if (libraryUUID && isLockedResponse(res)) lockedLibraries.add(libraryUUID);
    // The library is locked: drop the key this request carried and every saved page of the library
    // (also when no key was sent). If the stored key has changed since the request was sent, nothing
    // is dropped.
    if (libraryUUID && isLockedResponse(res) && libToken(libraryUUID) === sentLibToken) {
        if (sentLibToken) sessionStorage.removeItem(`stacknest.libtoken.${libraryUUID}`);
        // Neither is awaited. The first is for removals that failed earlier.
        retryPageRemovals();
        dropPages(libraryUUID);
    }
    return res;
}

/// JSON を返す GET ヘルパ。!ok の場合は Error を投げる（status 付き）。
/// Error の文と code は responseError を参照。
export async function apiJSON(path, opts = {}) {
    const res = await api(path, opts);
    if (!res.ok) throw await responseError(res);
    return res.json();
}

/// 失敗の応答から Error（status・locked 付き）を組む。locked は施錠による 403 のときだけ true。
/// G76: 本文が `{"error":{"message","code"}}` なら、message（サーバが Accept-Language で訳した文）と
/// code を Error に載せる。本文が読めない・形が違うときは「HTTP nnn」、
/// 施錠でない 403 は「サーバに断られました」。
export async function responseError(res) {
    const err = new Error(`HTTP ${res.status}`);
    err.status = res.status;
    err.locked = isLockedResponse(res);
    if (res.status === 403 && !err.locked) err.message = t("サーバに断られました");
    try {
        const body = await res.json();
        const info = body && typeof body === "object" ? body.error : null;
        if (info && typeof info === "object") {
            if (typeof info.message === "string" && info.message) err.message = info.message;
            if (typeof info.code === "string" && info.code) err.code = info.code;
        }
    } catch (_) { /* not JSON: keep the default message */ }
    return err;
}

/// G76: 検索の文字列が原因の 400（正規表現の検索のエラー）を表す code。
const SEARCH_ERROR_CODES = new Set([
    "invalid_pattern", "unknown_field", "empty_pattern",
    "pattern_too_long", "search_timed_out", "path_not_allowed",
]);

/// G76: apiJSON が投げた Error が検索のエラー（400 かつ上の code）か。
/// そうなら e.message をそのまま利用者に見せてよい（サーバが訳済み）。
export function isSearchError(e) {
    return !!e && e.status === 400 && SEARCH_ERROR_CODES.has(e.code);
}

/// サーバが混み合って断ったか（503 かつ `busy`）。e.message はサーバが訳した文なので、そのまま見せてよい。
export function isBusyError(e) {
    return !!e && e.status === 503 && e.code === "busy";
}

/// ライブラリ一覧。
export function listLibraries() { return apiJSON("/libraries"); }

/// 本の manifest（pageCount / direction("rtl"|"ltr"|null) / format / etag）。
export function fetchManifest(uuid, bookId) {
    return apiJSON(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/manifest`, { libraryUUID: uuid });
}

/// 4.2c-11: 隣接巻（dir="next"|"prev"）。該当なしは reply.book が null。
export async function fetchAdjacent(uuid, bookId, dir) {
    const reply = await apiJSON(
        `/libraries/${encodeURIComponent(uuid)}/books/${bookId}/adjacent?dir=${dir}`,
        { libraryUUID: uuid });
    return reply.book; // BookListItemDTO | null
}

/// ページ画像 URL のクエリ文字列を組み立てる（fetchPageBlob と分離し純関数としてテスト可能にする）。
/// maxw 省略/0 以下は原寸で付けない。version は manifest.etag を normalizeVersion 済みの値
/// （reader.js が PrefetchEngine ctx.version 経由で渡す）をそのまま使うこと — キャッシュキーの
/// 版と URL の版がずれると、relink 後の再取得が旧 immutable エントリで即答される本 bug が
/// 半分だけ直った状態で再発する。
export function pageQuery(maxw, version) {
    const params = [];
    if (maxw && maxw > 0) params.push(`maxw=${maxw}`);
    if (version) params.push(`v=${encodeURIComponent(version)}`);
    return params.length ? `?${params.join("&")}` : "";
}

/// ページ画像を取得（apiIndex は 0 始まり・maxw 省略時は原寸）。
/// AbortError は素通し（中断は正常系）。それ以外の !ok は status 付き Error。
/// 戻り値は `{ blob, noStore }`（review follow-up Finding 1 で `Blob` 単体から変更）。
/// `noStore` はサーバ応答の `Cache-Control: no-store`（?v= が現在版と食い違う＝relink 直後の
/// 旧版 URL）を表す。呼び出し側（prefetch.js）はバイト自体は表示に使ってよいが、
/// `noStore === true` のときは IndexedDB（putPage）への保存を必ずスキップすること
/// ―― でないと、relink で B に切り替わった直後に古い版キー(vA)の URL へ届いた B のバイトが
/// IndexedDB の vA キーの下に固定され、後で A に relink し戻ったとき A のキーが即ヒットして
/// B のページが（7日 purge まで）表示され続ける（本 no-store 機構が守ろうとしている core の再発）。
///
/// HTTP キャッシュ追随修正（G4d 見落とし fix）: ページ画像は `Cache-Control: immutable` の
/// 長期キャッシュ対象だが、URL がバージョンレスだと relink 後もブラウザの HTTP キャッシュが
/// 古いバイトを immutable として返し続け、それが新しい IndexedDB バージョンキーの下に固定
/// されてしまう（stale が sticky になる＝本 bug の core）。cover（fetchCoverBlob の `?v=`）
/// と同じ設計で、version がある時は `?v=` を URL に織り込んで immutable を健全化し
/// （同じ URL の中身は本当に変わらない＝未変更版は無料でキャッシュヒットする）、version が
/// 無い（manifest 取得失敗等のフォールバック）ときだけ `cache: "reload"` でブラウザキャッシュを
/// 明示バイパスする（版不明な URL の immutable エントリを信用しない）。
export async function fetchPageBlob(uuid, bookId, apiIndex, maxw, signal, version) {
    const q = pageQuery(maxw, version);
    const opts = { libraryUUID: uuid, signal };
    if (!version) opts.cache = "reload";   // 版不明フォールバック: 今日の URL 形のまま HTTP キャッシュだけ避ける
    // 施錠した書庫のページはブラウザの HTTP キャッシュに残さず、そこから読みもしない（版の有無より優先）。
    // 要求の側の指定なので、応答の no-store（版の食い違いの合図）の読み取りとはぶつからない。
    if (bypassesHTTPCache(uuid)) opts.cache = "no-store";
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/pages/${apiIndex}${q}`, opts);
    if (!res.ok) throw await responseError(res);
    const noStore = (res.headers.get("cache-control") || "").toLowerCase().includes("no-store");
    return { blob: await res.blob(), noStore };
}

/// 表紙を取得する。鍵は api() がヘッダ（Authorization・X-Library-Token）で送り、URL には載せない。
/// `?maxw=`・`?v=` は HTTP キャッシュのキー。施錠した書庫は `cache: "no-store"`（HTTP キャッシュを使わない）。
/// 戻り値は `{ blob, noStore }`（noStore は応答の `Cache-Control: no-store`＝版の食い違い。
/// 呼び出し側はメモリのキャッシュに入れない）。!ok は status 付き Error。
export async function fetchCoverBlob(uuid, bookId, { maxw, version, signal } = {}) {
    const q = pageQuery(maxw, version);
    const opts = { libraryUUID: uuid, signal };
    if (bypassesHTTPCache(uuid)) opts.cache = "no-store";
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/cover${q}`, opts);
    if (!res.ok) throw await responseError(res);
    const noStore = (res.headers.get("cache-control") || "").toLowerCase().includes("no-store");
    return { blob: await res.blob(), noStore };
}

/// 進行状況の書き込み（apiIndex は 0 始まり）。!ok は status 付き Error。
/// G26 Codex Important #1: `restart` は「ユーザーが明示的に『最初から』を選んだ」意思表示。
/// サーバは破損（打ち切り読み）本で保存済み位置を守るため後退書き込みを無視するが、
/// このキーが true のときだけは保護下限を 0 に落として書き込みを通す。
/// false のときはキー自体を送らない（旧サーバ互換・既定の body 形を変えない）。
export async function postProgress(uuid, bookId, apiIndex, restart = false) {
    const body = restart ? { page: apiIndex, restart: true } : { page: apiIndex };
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/progress`,
        { libraryUUID: uuid, method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body) });
    if (!res.ok) throw await responseError(res);
}

/// G48-3: EPUB 本体（/file）。foliate-js に File として渡す。
export async function fetchBookFileBlob(uuid, bookId) {
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/file`, { libraryUUID: uuid });
    if (!res.ok) throw await responseError(res);
    return res.blob();
}

/// G48-3: テキスト EPUB の読書位置（{spine, progress, cfi, engine}）。サーバ側で既読化もする。
export async function postEPUBProgress(uuid, bookId, locator) {
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/epub-progress`,
        { libraryUUID: uuid, method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(locator) });
    if (!res.ok) throw await responseError(res);
}

/// 本のページ方向を DB に書き戻す（"rtl" | "ltr" | null）。!ok は status 付き Error。
export async function postDirection(uuid, bookId, direction) {
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/direction`,
        { libraryUUID: uuid, method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ direction }) });
    if (!res.ok) throw await responseError(res);
}

/// G17 T6b: 特定ページの単頁/見開き override を書き戻す（page: apiIndex(0始まり)、
/// mode: 0=forcePair / 1=forceSolo / null=クリア＝自動判定に戻す）。RW 必須（!ok は status 付き Error）。
export async function postPageLayout(uuid, bookId, page, mode) {
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/books/${bookId}/page-layout`,
        { libraryUUID: uuid, method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ page, mode }) });
    if (!res.ok) throw await responseError(res);
}

/// browse 制約（[{column,value},...] 形式）→ &browse=<URL-encoded JSON>。空なら ""。
/// constraints は [{column: "genre", value: "SF"}, ...] の配列。
export function browseParam(constraints) {
    if (!constraints || constraints.length === 0) return "";
    return `&browse=${encodeURIComponent(JSON.stringify(constraints))}`;
}

/// ファセット候補値。field は SQL 列名（"genre"|"author"|"series"|"neta"|"keyword_a"|"keyword_b"|"keyword_c"）。
/// upper browse 制約（[{column,value},...]）と検索 q で絞った distinct 値の配列を返す。
/// サーバは [String] をそのまま返すため、戻り値は string の配列。
export function fetchFacet(uuid, field, { browse = [], q = "" } = {}) {
    const path = `/libraries/${encodeURIComponent(uuid)}/facets/${encodeURIComponent(field)}`
        + `?q=${encodeURIComponent(q)}${browseParam(browse)}`;
    return apiJSON(path, { libraryUUID: uuid });
}

/// ロック庫の解錠。成功で libraryToken を sessionStorage に保存し、その書庫の保存済みのページを捨てる。
/// 戻り値は文字列なので、呼び手は `=== "ok"` で比べる: "ok"（鍵を受け取った）・
/// "wrongPassword"（`X-StackNest-Refusal: password` の付いた 403）・"refused"（ほかの理由で断られた・鍵が届かない）。
export async function unlockLibrary(uuid, password) {
    const res = await api(`/libraries/${encodeURIComponent(uuid)}/unlock`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ password }),
    });
    // The lock mark wins, as in the app.
    if (res.status === 403 && !isLockedResponse(res) && res.headers?.get("X-StackNest-Refusal") === "password") return "wrongPassword";
    if (res.status === 401 || res.status === 403 || res.status === 400) return "refused";
    if (!res.ok) {
        const err = new Error(`HTTP ${res.status}`);
        err.status = res.status;
        throw err;
    }
    const json = await res.json();
    if (json && typeof json.libraryToken === "string") {
        saveLibToken(uuid, json.libraryToken);
        dropPages(uuid);   // not awaited
        return "ok";
    }
    return "refused";
}
