// SPDX-License-Identifier: MIT
// StackNest Web — books ブラウズ（list/grid・ページ切替・検索・ソート・表紙・詳細モーダル）。
// 状態は URL（#/lib/<uuid>?page=&q=&sort=）に反映し、表示モード/per/sort は localStorage に記憶する。

import { api, apiJSON, browseParam, fetchFacet, fetchManifest, isBusyError, isLockedResponse, isSearchError, responseError } from "./api.js";
import { CoverCache, CoverLoader } from "./cover-loader.js";
import { registerResetHook } from "./session-reset.js";
import { retryLater, startLiveSync, stopLiveSync } from "./livesync.js";
import { offersEPUBResume, isEPUBFilename } from "./epub-locator.js";
import { t } from "./i18n.js";

// ---- localStorage キー（端末ごとの表示設定） --------------------------------
const VIEW_KEY = "stacknest.books.view";   // "list" | "grid" | "column"
const PER_KEY = "stacknest.books.per";     // 50 | 100 | 200
const SORT_KEY = "stacknest.books.sort";   // title | series | dateAdded | lastRead
const ORDER_KEY = "stacknest.books.order"; // asc | desc
const SCROLLMODE_KEY = "stacknest.books.scrollmode"; // "paged" | "infinite"

const SORT_OPTIONS = [
    { value: "title", label: t("タイトル") },
    { value: "series", label: t("シリーズ") },
    { value: "dateAdded", label: t("追加日") },
    { value: "lastRead", label: t("最終読書日") },
];
const SORT_VALUES = new Set(SORT_OPTIONS.map((o) => o.value));
const PER_OPTIONS = [50, 100, 200];
const ORDER_VALUES = new Set(["asc", "desc"]);
const SCROLLMODE_VALUES = new Set(["paged", "infinite"]);
// ソートキーごとの自然な既定方向（サーバの BookSortKey.defaultOrder と一致させる）。
const DEFAULT_ORDER = { title: "asc", series: "asc", dateAdded: "desc", lastRead: "desc" };

const VIEW_VALUES = new Set(["list", "grid", "column"]);
function getView() {
    const v = localStorage.getItem(VIEW_KEY);
    return VIEW_VALUES.has(v) ? v : "list";
}
function setView(v) { localStorage.setItem(VIEW_KEY, VIEW_VALUES.has(v) ? v : "list"); }

/// iPhone 幅（狭幅）判定。column モードのフルスクリーン stepper の出し分けに使う。
function isNarrow() { return window.matchMedia("(max-width:767px)").matches; }

// ---- browse（ファセット ドリルダウン）定義 ----------------------------------
// レベル順: ジャンル → 作者 → シリーズ。SQL 列名 / 日本語ラベル / URL クエリ名。
const BROWSE_LEVELS = [
    { column: "genre", label: t("ジャンル"), param: "g" },
    { column: "author", label: t("作者"), param: "a" },
    { column: "series", label: t("シリーズ"), param: "s" },
];

/// query（parseRoute の query）から各レベルの選択値を読み出す。
/// 返り値は { genre, author, series }（未選択は ""）。
function browseSelection(query) {
    const sel = {};
    for (const lv of BROWSE_LEVELS) sel[lv.column] = query[lv.param] || "";
    return sel;
}

/// 選択値 { genre, author, series } → browse 制約配列 [{column,value},...]。
/// 値のあるレベルだけを BROWSE_LEVELS の順で含める。
function browseConstraints(sel) {
    const out = [];
    for (const lv of BROWSE_LEVELS) {
        const v = sel[lv.column];
        if (v) out.push({ column: lv.column, value: v });
    }
    return out;
}

function getPer() {
    const n = parseInt(localStorage.getItem(PER_KEY) || "", 10);
    return PER_OPTIONS.includes(n) ? n : 100;
}
function setPer(n) { if (PER_OPTIONS.includes(n)) localStorage.setItem(PER_KEY, String(n)); }

function getSort() {
    const s = localStorage.getItem(SORT_KEY);
    return SORT_VALUES.has(s) ? s : "title";
}
function setSort(s) { if (SORT_VALUES.has(s)) localStorage.setItem(SORT_KEY, s); }

function getOrder(sort) {
    const o = localStorage.getItem(ORDER_KEY);
    return ORDER_VALUES.has(o) ? o : (DEFAULT_ORDER[sort] || "asc");
}
function setOrder(o) { if (ORDER_VALUES.has(o)) localStorage.setItem(ORDER_KEY, o); }

/// スクロール表示モード（ページ表示 / 無限スクロール）。既定は "paged"。
function getScrollMode() {
    const v = localStorage.getItem(SCROLLMODE_KEY);
    return SCROLLMODE_VALUES.has(v) ? v : "paged";
}
function setScrollMode(v) { if (SCROLLMODE_VALUES.has(v)) localStorage.setItem(SCROLLMODE_KEY, v); }

// 無限スクロールの IntersectionObserver は描画ごとに 1 つだけ存在させる。
// 次の描画（フィルタ変更等）の冒頭で前回分を必ず disconnect してリークを防ぐ。
let infObserver = null;
function resetInfiniteScroll() {
    if (infObserver) { infObserver.disconnect(); infObserver = null; }
}

// D5: 一覧→リーダー→戻る のスクロール位置復元。リーダーは render() を経由せず appEl を直接
// 操作するため（app.js の Pack B スクロール保存が働かない）、ここで hash 単位に明示保存/復元する。
// key は「開いた時点の一覧 hash（絞り込み・並び順・ページ込み）」。戻り先(from=)が同一 hash なので
// 一致したときだけ復元する（フィルタを変えて戻った場合は key 不一致＝古い位置を当てない）。一回消費。
// 保留は常に高々 1 件（save 前に clear）＝無制限成長なし。
// Codex Low fix: 保存時刻を持ち、リーダーから戻らず別画面へ抜けた（例: 閲覧中に配信 OFF→
// handleLibraryUnshared が #/libraries 直行）残存エントリが後日同一 hash 再訪で誤復元されるのを、
// STALE_MS 超過で破棄して防ぐ（時間で bound）。
const listScrollMemory = new Map();
const LIST_SCROLL_STALE_MS = 600000;   // 10 分。通常のリーダー往復はこの窓で完結する。

function saveListScroll(hash) {
    listScrollMemory.clear();
    listScrollMemory.set(hash, { y: window.scrollY, t: Date.now() });
}

function restoreListScrollIfPending(hash) {
    const rec = listScrollMemory.get(hash);
    if (!rec) return;
    listScrollMemory.delete(hash); // 一回だけ（以後の同一 hash 再描画＝live-sync 等では復元しない）
    if (Date.now() - rec.t > LIST_SCROLL_STALE_MS) return;  // 戻らなかった古い保留は破棄
    const y = rec.y;
    // Codex Medium fix: 無限スクロール（"無限"）では戻り時に最初のページしか描画されておらず、
    // 保存 y（ページ 3+ でスクロールして得た位置）に doc 高が足りず scrollTo が clamp される。
    // clamp 位置で無限スクロールの sentinel が次ページを読み込む→ doc が伸びるので、目標 y に届くまで
    // 短時間リトライして追従する。paged モード（全件描画済）では初回で一致し即座に停止する。
    // Codex Low fix: ユーザー操作（wheel/touch/key）or 画面遷移（hash 変化）でリトライを中止する
    // （手動スクロールを奪わない・別画面で scrollTo しない）。到達不能でも maxTries で必ず止まる。
    let tries = 0, cancelled = false;
    const maxTries = 40;   // 40 × 50ms = 最大 2s
    const cleanup = () => {
        window.removeEventListener("wheel", cancel);
        window.removeEventListener("touchstart", cancel);
        window.removeEventListener("keydown", cancel);
    };
    function cancel() { cancelled = true; cleanup(); }
    window.addEventListener("wheel", cancel, { passive: true });
    window.addEventListener("touchstart", cancel, { passive: true });
    window.addEventListener("keydown", cancel);
    const step = () => {
        if (cancelled || location.hash !== hash) { cleanup(); return; }
        window.scrollTo(0, y);
        tries += 1;
        if (Math.abs(window.scrollY - y) > 2 && tries < maxTries) setTimeout(step, 50);
        else cleanup();
    };
    requestAnimationFrame(step);
}

// ---- 1 件分のメタ表示用ヘルパ -----------------------------------------------

/// シリーズ + 巻数（巻は整数なら整数表示・小数は小数のまま）。シリーズ無しは空文字。
/// 巻数の表示文字列。整数は小数点なし・小数はそのまま（例 1 → "1", 1.5 → "1.5"）。
/// 値が無ければ null。
function volumeLabel(volume) {
    if (volume === null || volume === undefined) return null;
    return String(Number(volume));
}

function seriesLabel(book) {
    if (!book.series) return "";
    const vol = volumeLabel(book.volume);
    return vol === null ? book.series : t("{series} 第{vol}巻", { series: book.series, vol });
}

/// 進行状況「lastPage+1 / pages」。lastPage が null なら null（非表示）。
function progressLabel(book) {
    if (book.lastPage === null || book.lastPage === undefined) return null;
    if (book.pages === null || book.pages === undefined) return null;
    return `${book.lastPage + 1} / ${book.pages}`;
}

// ---- SVG 生成ヘルパ（el は HTML 名前空間専用なので SVG 用に分ける） ----------
// XSS 回避のため innerHTML は使わず、SVG 要素も DOM API（createElementNS）で組む。
const SVG_NS = "http://www.w3.org/2000/svg";

/// SVG 要素を生成する。attrs は属性、children は SVG 子要素配列。
function svgEl(tag, attrs = {}, children = []) {
    const node = document.createElementNS(SVG_NS, tag);
    for (const [k, v] of Object.entries(attrs)) {
        if (v === false || v === null || v === undefined) continue;
        node.setAttribute(k, String(v));
    }
    for (const c of [].concat(children)) {
        if (c === null || c === undefined || c === false) continue;
        node.append(c);
    }
    return node;
}

/// grid アイコン（SF Symbols `square.grid.2x2` 相当）: 2×2 の角丸四角 4 個。
function gridIconSVG() {
    const r = (x, y) => svgEl("rect", {
        x, y, width: 7, height: 7, rx: 1.6, ry: 1.6,
        fill: "none", stroke: "currentColor", "stroke-width": 1.6,
    });
    return svgEl("svg", {
        class: "tb-icon", viewBox: "0 0 20 20",
        "aria-hidden": "true", focusable: "false",
    }, [r(2, 2), r(11, 2), r(2, 11), r(11, 11)]);
}

/// list アイコン（SF Symbols `list.bullet` 相当）: 行頭の点 + 横線 3 行。
function listIconSVG() {
    const kids = [];
    const ys = [4, 10, 16];
    for (const y of ys) {
        kids.push(svgEl("circle", { cx: 3.5, cy: y, r: 1.4, fill: "currentColor" }));
        kids.push(svgEl("line", {
            x1: 7.5, y1: y, x2: 18, y2: y,
            stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round",
        }));
    }
    return svgEl("svg", {
        class: "tb-icon", viewBox: "0 0 20 20",
        "aria-hidden": "true", focusable: "false",
    }, kids);
}

/// カラム アイコン（Finder カラム表示相当）: 角丸四角を縦 3 列に分割。
function columnIconSVG() {
    const outer = svgEl("rect", {
        x: 2, y: 3, width: 16, height: 14, rx: 2, ry: 2,
        fill: "none", stroke: "currentColor", "stroke-width": 1.6,
    });
    const mk = (x) => svgEl("line", {
        x1: x, y1: 3, x2: x, y2: 17, stroke: "currentColor", "stroke-width": 1.6,
    });
    return svgEl("svg", {
        class: "tb-icon", viewBox: "0 0 20 20",
        "aria-hidden": "true", focusable: "false",
    }, [outer, mk(7.3), mk(12.7)]);
}

// 表紙は鍵をヘッダに載せた fetch で取り、blob: の URL をメモリのキャッシュに持つ（cover-loader.js）。
// 描画のたびに coverLoader.cancelAll() で前の描画の取得を止める（キャッシュは残す）。
// 片付け（ペアリングの解除・401）ではキャッシュの URL を全部返す。
const coverCache = new CoverCache();
const coverLoader = new CoverLoader({ cache: coverCache });
registerResetHook(() => {
    coverLoader.cancelAll({ all: true });
    coverCache.clear();
});

/// 書庫の画面を離れるとき（リーダー・書庫の一覧へ）に表紙の取得を止める（キャッシュは残す）。
export function cancelCoverLoads() { coverLoader.cancelAll(); }

/// 表紙の <img> を作る（版が無ければ null＝呼び出し側がプレースホルダを出す）。
/// src は画面の近くに来てから（キャッシュにあればすぐ）入り、入った後に materializeCover で出す。
/// 失敗したときは空の枠のまま（cover-materialize の不透明度 0 のまま）。
/// keep: 描画のやり直しで取得を止めない（詳細の表紙）。
function coverImage(uuid, book, maxw, attrs, { keep = false } = {}) {
    if (!book.coverVersion) return null;
    const img = document.createElement("img");
    for (const [k, v] of Object.entries(attrs)) img.setAttribute(k, v);
    img.classList.add("cover-materialize");
    coverLoader.attach(img, {
        uuid, bookId: book.id, maxw, version: book.coverVersion, keep,
        onReady: materializeCover,
    });
    return img;
}

// ---- books 取得（ページ単位） ----------------------------------------------

/// /books を 1 ページ分取得する（無限スクロールの次ページ追記でも再利用）。
/// 返り値は apiJSON の生 JSON（items/total/perPage 等）。
function fetchBooksPage(uuid, { q, sort, order, page, per, browse }) {
    return apiJSON(
        `/libraries/${encodeURIComponent(uuid)}/books`
        + `?q=${encodeURIComponent(q)}&sort=${encodeURIComponent(sort)}`
        + `&order=${encodeURIComponent(order)}`
        + `&page=${page}&per=${per}`
        + browseParam(browse),
        { libraryUUID: uuid },
    );
}

/// G76: 画面の 1 ページ目を取得する。検索のエラー（正規表現が読めない等の 400）は投げずに
/// `{ data: 空の一覧, searchError: サーバの文 }` を返し、検索欄の下に文を出せるようにする。
/// それ以外のエラー（404・403・500 など）は今のまま投げる。成功は `searchError: null`。
/// searchErrorCode はそのときの code（成功は null）。
export async function loadBooksPage(uuid, params) {
    try {
        return { data: await fetchBooksPage(uuid, params), searchError: null, searchErrorCode: null };
    } catch (e) {
        if (isSearchError(e)) {
            return { data: { items: [], total: 0 }, searchError: e.message, searchErrorCode: e.code };
        }
        throw e;
    }
}

/// G76: ファセットの列の取得に失敗したとき、列に出す文（出さないなら null）。
/// 列は上の列の選択だけで探すので、一覧（全部の選択）は取れても列だけ検索のエラー（時間切れ等）に
/// なることがある。検索のエラーはサーバの文を出す。ただし同じ文が検索欄の下に出ていれば（shownSearchError）
/// 二重に出さない。混雑の断りもサーバの文を出す。ほかの失敗は今までどおり「読み込み失敗」。
export function facetErrorText(e, shownSearchError) {
    if (isBusyError(e)) return e.message;
    if (!isSearchError(e)) return t("読み込み失敗");
    if (shownSearchError && e.message === shownSearchError) return null;
    return e.message;
}

/// G76: ファセットの列の取得の失敗を列に出す（facetErrorText が null なら待ちの印を外すだけ）。
export function showFacetError(loading, e, shownSearchError) {
    const text = facetErrorText(e, shownSearchError);
    if (text === null) { loading.remove(); return; }
    loading.textContent = text;
}

/// G76: 描画を始めた時点の hash を控え、「その後 hash が動いたか」を返す関数を作る。
/// 取得に時間がかかる間（正規表現の打ち切りは約 2 秒）に利用者が検索を直すと、新しい描画が
/// 先に終わり、古い応答が後から届く。古い応答で描き直さないよう、取得の後でこれを確かめて捨てる。
/// startHash を省くと今の hash を使う（renderLib は route の時点の hash を渡す）。
export function hashGuard(getHash = () => location.hash, startHash = getHash()) {
    return () => getHash() !== startHash;
}

/// G76: この検索の結果のあとライブ同期を続けてよいか。打ち切り（search_timed_out）のときは
/// 変更の通知のたびに同じ重い検索をかけ直さないよう、文字が変わるまで止める。
/// 列が打ち切られたとき（facetTimedOut）も同じ。
export function keepsLiveSync(searchErrorCode, facetTimedOut = false) {
    return searchErrorCode !== "search_timed_out" && !facetTimedOut;
}

// 今描いている画面の書庫と検索語、その列が打ち切られたか。書庫か検索語が変わると忘れる。
let facetSearch = { uuid: null, q: null, timedOut: false };
registerResetHook(() => { facetSearch = { uuid: null, q: null, timedOut: false }; });

/// 画面を描くときに呼ぶ。同じ書庫・同じ検索語の列が、前に打ち切られていれば true。
function enterFacetSearch(uuid, q) {
    if (facetSearch.uuid !== uuid || facetSearch.q !== q) facetSearch = { uuid, q, timedOut: false };
    return facetSearch.timedOut;
}

/// 列の取得が失敗したときに呼ぶ。uuid・q はその列を頼んだ画面のもの。打ち切りならライブ同期を止める。
/// 今の画面と書庫か検索語が違えば、前の画面の遅れた失敗なので何もしない。
function noteFacetFailure(uuid, q, e) {
    if (!isSearchError(e) || e.code !== "search_timed_out") return;
    if (facetSearch.uuid !== uuid || facetSearch.q !== q) return;
    facetSearch.timedOut = true;
    stopLiveSync();
}

/// 無限スクロールの続きが取れなかったときの文。混雑の断りはサーバの文を出す（どちらもタップで再試行できる）。
export function nextPageErrorText(e) {
    return isBusyError(e) ? e.message : t("読み込みに失敗しました。タップで再試行");
}

/// G76: 描き直しの前に、フォーカス中の検索欄の文字とキャレットを控える。
/// 検索欄にフォーカスが無ければ null。find は今の画面の検索欄を返す関数（試験で差し替える）。
export function captureSearchInput(doc, find = () => doc.querySelector(".books-search")) {
    const input = find();
    if (!input || !doc || doc.activeElement !== input) return null;
    return {
        value: input.value,
        start: input.selectionStart,
        end: input.selectionEnd,
        direction: input.selectionDirection,
    };
}

/// G76: 控えた文字・キャレット・フォーカスを新しい検索欄に移す（render の後に呼ぶ）。
/// 取得の間に打ち足して文字が変わっていたら true（呼び出し側が検索をかけ直す）。
export function carrySearchInput(state, input) {
    if (!state || !input) return false;
    const changed = input.value !== state.value;
    input.value = state.value;
    input.focus();
    if (typeof state.start === "number" && typeof state.end === "number") {
        try {
            input.setSelectionRange(state.start, state.end, state.direction || "none");
        } catch (_) { /* some input types reject selection APIs */ }
    }
    return changed;
}

/// ライブラリの画面への route（app.js の renderLib）。route がこの画面を解いた時点の hash と検索欄を
/// **最初に**控える（スケルトンの描画・鍵の確かめ（per=1）の待ちより前。その待ちの間に打った文字を
/// 「取得の間に打った」と数え、描き直しで消さないため。searchCarryPlan）。新しく入るときはスケルトンを出し、
/// 施錠の 403 は解錠（onLocked。確かめの後の一覧の取得で施錠されていたときも）、404 は配信停止（onUnshared）、
/// ほかの失敗（施錠でない 403 も）はサーバの文を載せて投げる。
/// ただし、同じ書庫の一覧が出ているときの混雑の断りは投げず、画面を残して後で描き直す（keepShownScreen）。
/// 描き直しの入口（操作・ライブ同期・幅の変化など）はどれもここを通るので、混雑はここだけで受ける。
/// deps: { doc, getHash, isFreshEntry, showSkeleton, probe, onLocked, onUnshared, renderBooks, toast, route }。
/// renderBooks(uuid, query, routeHash, searchStart) を呼ぶ。
export async function openLibraryRoute(uuid, query, deps) {
    const routeHash = deps.getHash();
    const searchStart = captureSearchStart(deps.doc);
    const run = ++routeRun;
    // 後から始まった描き直しか、移った先の画面が引き受けている。
    const takenOver = () => run !== routeRun || deps.getHash() !== routeHash;
    stopBusyWait();
    try {
        if (deps.isFreshEntry()) deps.showSkeleton();
        const res = await deps.probe();
        if ((res.status === 403 || res.status === 404) && takenOver()) return undefined;
        if (isLockedResponse(res)) return deps.onLocked();
        if (res.status === 404) return deps.onUnshared();
        if (!res.ok) throw await responseError(res);
        return await deps.renderBooks(uuid, query, routeHash, searchStart);
    } catch (e) {
        if (!isBusyError(e) && !e?.locked) throw e;
        if (takenOver()) return undefined;
        if (e.locked) return deps.onLocked();
        if (!shownScreenFor(uuid)) throw e;
        keepShownScreen(e, query, deps);
        return undefined;
    } finally {
        // 残したとき以外は、前の混雑の文を片付ける。
        if (run === routeRun && !busyRedraw) dismissBusyToast();
    }
}

// ---- 混雑で断られた描き直し -------------------------------------------------

// 今出ている一覧の画面 { uuid, root, facets, requestedQ }。facets は列の番号 → { key, values }（出ている値）。
// requestedQ は、描き直しが断られて残している間だけ入る、最後に頼んだ検索語。
let shownScreen = null;
// 残した画面の描き直しの待ち { route, cancel } と、出しているトースト。
let busyRedraw = null;
let busyToast = null;
// openLibraryRoute を呼ぶたびに進む番号。
let routeRun = 0;

/// uuid の一覧の画面が今出ていれば返す。エラー・解錠・リーダー・ほかの画面に替わっていれば null。
function shownScreenFor(uuid) {
    return shownScreen && shownScreen.uuid === uuid && shownScreen.root.isConnected ? shownScreen : null;
}

/// 画面を残し、サーバの文と再試行のトーストを出す。押さなくても、間隔の後かタブが見えたときに 1 回描き直す。
/// 描き直しは今の URL から描くので、最後に頼んだ状態になり、止まっていたライブ同期も始まる。
function keepShownScreen(e, query, deps) {
    shownScreen.requestedQ = query.q || "";
    // ひとりでに起きた描き直しが続けて断られても、出ているトーストはそのままにする。
    if (!busyToast || !busyToast.isConnected) {
        busyToast = deps.toast(e.message, { actionLabel: t("再試行"), onAction: () => deps.route() });
    }
    busyRedraw = {
        route: () => deps.route(),
        cancel: retryLater(() => { busyRedraw = null; deps.route(); }),
    };
}

function stopBusyWait() {
    if (busyRedraw) busyRedraw.cancel();
    busyRedraw = null;
}

function dismissBusyToast() {
    if (busyToast) busyToast.remove();
    busyToast = null;
}

/// 書庫の画面を離れるときに、混雑の後の描き直しの待ちとトーストを片付ける。
export function cancelBusyRedraw() {
    stopBusyWait();
    dismissBusyToast();
}
registerResetHook(() => { cancelBusyRedraw(); shownScreen = null; });

/// G76: 描画を始めた時点（取得の前）の検索欄の文字と、その欄を描いたときの検索語（dataset.q）を控える。
/// フォーカスの有無は問わない（取得の間にフォーカスして打つこともある）。欄が無ければ null。
export function captureSearchStart(doc, find = () => doc.querySelector(".books-search")) {
    const input = find();
    if (!input) return null;
    return { value: input.value, q: input.dataset ? input.dataset.q : undefined };
}

/// G76: 描き直しで、フォーカス中の検索欄の文字をどう扱うか。
/// - "none": フォーカスが無い（何もしない）。
/// - "carry": 欄の文字を新しい欄へ移す（captureSearchInput → carrySearchInput）。同じ検索の描き直し
///   （ライブ同期・リサイズ・保留の解除）や、取得の間に打ち足したとき。まだ送っていない打ちかけも落とさない。
/// - "adopt": 別の検索へ移る描画（履歴の「戻る」・自分の検索の到着）で、取得の間に打っていない
///   → 行き先の URL の語を採る（前の語を移すと、デバウンスがその語へ navigate し直して「戻る」を打ち消す）。
/// kept は描く直前の captureSearchInput、start は描画を始めた時点の captureSearchStart、destQ は行き先の q。
export function searchCarryPlan({ kept, start, destQ }) {
    if (!kept) return "none";
    if (!start || start.q === destQ) return "carry";
    return kept.value !== start.value ? "carry" : "adopt";
}

/// G76: searchCarryPlan の答えを新しい欄に当てる。検索をかけ直すべきなら true。
/// adopt はフォーカスだけ移し、文字が同じならキャレットの位置を保つ（違えば末尾へ）。
export function keepSearchInput(plan, kept, input) {
    if (plan === "carry") return carrySearchInput(kept, input);
    if (plan !== "adopt" || !kept || !input) return false;
    if (kept.value === input.value) {
        carrySearchInput(kept, input);
        return false;
    }
    const end = input.value.length;
    carrySearchInput({ value: input.value, start: end, end, direction: "none" }, input);
    return false;
}

/// G76: 本の画面の検索欄を作る。この欄を描いた検索語を dataset.q に残す
/// （次の描画の searchCarryPlan が「同じ検索の描き直しか」を見る）。
export function buildSearchInput(el, q) {
    const search = el("input", {
        type: "search", class: "books-search", placeholder: t("タイトル・シリーズ・著者で検索"),
        value: q, autocomplete: "off", autocapitalize: "off",
        autocorrect: "off", spellcheck: "false", "aria-label": t("検索"),
    });
    search.dataset.q = q;
    return search;
}

/// G76: 画面を描き、フォーカス中の検索欄の文字を新しい欄（input）へどう引き継ぐかを searchCarryPlan で決めて当てる。
/// start は描画を始めた時点の captureSearchStart、destQ は行き先の q。打ち足した文字を移したら schedule()（検索のかけ直し）。
export function renderKeepingSearchInput({ doc, start, destQ, input, render, schedule }) {
    const kept = captureSearchInput(doc);
    const plan = searchCarryPlan({ kept, start, destQ });
    render();
    if (keepSearchInput(plan, kept, input)) schedule();
}

/// G76 (smoke 4-3): ライブ同期の通知で今すぐ画面を描き直してよいか。
/// 描き直しは検索欄を作り直すため、IME で変換している途中だと変換が確定扱いになり、
/// キャレットが先頭へ飛び、未確定の文字で検索が走る。今の画面の検索欄（find が返すもの）に
/// フォーカスがあり、その欄が変換中の印（dataset.composing）を持つときだけ "defer"（保留）。
/// 印は欄そのものに付けるので、画面を離れた・欄が作り直された・欄が消えたときは
/// 古い欄の印を見ずに "reload" になり、描き直しが止まりっぱなしにならない。
export function liveReloadAction(doc, find = () => doc.querySelector(".books-search")) {
    const input = find();
    if (input && doc && doc.activeElement === input
        && input.dataset && input.dataset.composing === "1") return "defer";
    return "reload";
}

/// G76 (smoke 4-3): 検索欄のデバウンス（300ms）が切れたときに何をするか。
/// - "wait": まだ変換中（未確定の文字で検索しない。compositionend がもう一度呼ぶ）。
/// - "search": 確定した文字が今の検索（q）と違う → 検索する。検索の navigate は画面全体を
///   最新の取得で描き直すので、保留していたライブ同期の描き直しも兼ねる（二重に描かない）。
/// - "reload": 文字は q と同じ（変換を取り消した等で hash が変わらず描き直しが起きない）が
///   保留がある → 保留していた描き直しを 1 回だけ行う。
/// - "none": 何もしない（今までどおり）。
export function settledSearchAction({ composing, value, q, reloadPending }) {
    if (composing) return "wait";
    if (value !== q) return "search";
    return reloadPending ? "reload" : "none";
}

/// G76 (smoke 4-3): 今の画面の検索欄が変換中なら、その欄に保留の印（dataset.reloadPending）を
/// 付けて true（呼び出し側は描き直さない）。印は欄の compositionend → settledSearchAction で解く。
/// ライブ同期の通知のときと、取得を終えて画面を描く直前（取得の間に変換が始まった場合）の両方で使う。
export function holdRedrawWhileComposing(doc) {
    if (liveReloadAction(doc) !== "defer") return false;
    const input = doc.querySelector(".books-search");
    if (!input) return false;
    input.dataset.reloadPending = "1";
    return true;
}

/// G76 (smoke 4-3): ライブ同期の onReload。今の画面の検索欄が変換中なら描き直さず保留の印を付け、
/// そうでなければ今までどおり route() を 1 回呼ぶ。
export function makeReloadHandler(doc, route) {
    return () => {
        if (holdRedrawWhileComposing(doc)) return;
        route();
    };
}

/// G76 (smoke 4-3): 検索欄のデバウンス（300ms）が切れたときの処理。settledSearchAction の答えを実行し、
/// その答えを返す。navigate(value) は検索の hash へ移す関数、getHash は今の hash、route は描き直し。
export function runSettledSearch({ search, q, getHash, navigate, route }) {
    const action = settledSearchAction({
        composing: search.dataset.composing === "1", value: search.value, q,
        reloadPending: search.dataset.reloadPending === "1",
    });
    if (action === "search") {
        // 描き直しが保留されていても、検索の navigate が最新の取得で画面ごと描き直すので
        // ここで別に route() しない（二重の描き直しを避ける）。
        const before = getHash();
        navigate(search.value);
        // 描き直しを保留したまま（この欄の q が hash より古い）だと、navigate が今の hash と
        // 同じになって hashchange が起きないことがある。そのときは保留の分をここで描く。
        if (getHash() === before && search.dataset.reloadPending === "1") {
            delete search.dataset.reloadPending;
            route();
        }
    } else if (action === "reload") {
        // 欄が描き直しで外れていたら（新しい画面が持っている）描き直さない。
        // "search" の側は今までどおり外れていても navigate する（打った検索を落とさない）。
        if (search.isConnected === false) return action;
        delete search.dataset.reloadPending;
        route();
    }
    return action;
}

/// G76 (smoke 4-3): 検索欄に変換中の印（dataset.composing）を付け外しし、検索のデバウンスを組む。
/// 印は欄そのものに置く（ライブ同期の onReload が今の画面の欄から読む。liveReloadAction）。
/// compositionend と最後の input の順はブラウザで違うが、どちらの順でも印は外れ、検索が組まれる。
export function attachSearchComposition(search, scheduleSearch) {
    const isComposing = () => search.dataset.composing === "1";
    search.addEventListener("compositionstart", () => { search.dataset.composing = "1"; });
    search.addEventListener("compositionend", () => {
        delete search.dataset.composing;
        scheduleSearch();
    });
    // compositionend が来ないままフォーカスが外れた場合の保険。印を外し、保留があれば解く
    // （フォーカスが無ければ liveReloadAction はもう保留しないが、すでに保留した分を漏らさない）。
    search.addEventListener("blur", () => {
        if (!isComposing() && search.dataset.reloadPending !== "1") return;
        delete search.dataset.composing;
        scheduleSearch();
    });
    search.addEventListener("input", (ev) => {
        // 変換中は無視。確定は compositionend で拾う。compositionstart が来ない場合に備え、
        // isComposing の input でも印を付ける。
        if (ev.isComposing) { search.dataset.composing = "1"; return; }
        // 印があるのに変換中でない input が来た＝compositionend を取りこぼした。印を外して進める
        // （残ったままだと検索もライブ同期の描き直しも止まりっぱなしになる）。
        // isComposing を持たないブラウザ（古い Safari。undefined）では変換中の input でも
        // 外してしまうので、明示的に false のときだけ外す。undefined なら今までどおり印があれば無視。
        if (ev.isComposing === false && isComposing()) delete search.dataset.composing;
        if (isComposing()) return;
        scheduleSearch();
    });
}

/// 取得済み items を既存コンテナ（.book-list / .book-grid）へ追記する。
/// view に応じて listView/gridView でノードを組み、その子要素を container へ移す
/// （ビルダを丸ごと再利用するため、行/カードの構築ロジックを二重持ちしない）。
function appendItems(container, uuid, items, view, deps) {
    const built = view === "grid" ? gridView(uuid, items, deps) : listView(uuid, items, deps);
    while (built.firstChild) container.append(built.firstChild);
}

// ---- スケルトン（読込中プレースホルダ・G17 Pack B） --------------------------
// 最終レイアウト（.book-row / .book-tile）と同じ骨格に .skeleton-block（淡いシマー・
// style.css 側で定義）を重ねた偽コンテンツ。実データではないので aria-hidden で
// スクリーンリーダーから隠す。件数はビューポート幅に厳密対応させず「そこそこ埋まる」
// 固定件数で十分とする（brief 通り）。

const SKELETON_COUNT = 8;

/// list 表示 1 行分のスケルトン（.book-row と同じ骨格）。
function skeletonRow(deps) {
    const { el } = deps;
    return el("div", { class: "book-row skeleton-row", "aria-hidden": "true" }, [
        el("div", { class: "book-row-thumb skeleton-block" }),
        el("div", { class: "book-row-main" }, [
            el("div", { class: "skeleton-block skeleton-line skeleton-line-title" }),
            el("div", { class: "skeleton-block skeleton-line skeleton-line-meta" }),
        ]),
    ]);
}

/// grid 表示 1 タイル分のスケルトン（.book-tile と同じ骨格）。
function skeletonTile(deps) {
    const { el } = deps;
    return el("div", { class: "book-tile skeleton-tile", "aria-hidden": "true" }, [
        el("div", { class: "grid-cover-wrap skeleton-block" }),
        el("div", { class: "skeleton-block skeleton-line skeleton-line-grid" }),
    ]);
}

/// view に応じたスケルトン要素を count 個生成して配列で返す（呼び出し側が
/// container へ append するか、丸ごと DOM を組むかを選べるように配列のまま返す）。
function buildSkeletonItems(view, deps, count = SKELETON_COUNT) {
    const nodes = [];
    for (let i = 0; i < count; i++) nodes.push(view === "grid" ? skeletonTile(deps) : skeletonRow(deps));
    return nodes;
}

/// container（.book-list / .book-grid）の末尾へスケルトンを追記する
/// （無限スクロールの次ページ取得中に使う）。あとで removeSkeletonNodes で剥がせるよう
/// 追加したノード配列を返す。
function appendSkeletonItems(container, view, deps, count) {
    const nodes = buildSkeletonItems(view, deps, count);
    for (const n of nodes) container.append(n);
    return nodes;
}

function removeSkeletonNodes(nodes) {
    for (const n of nodes) n.remove();
}

/// books 画面全体のスケルトン（ツールバー概形 + list/grid プレースホルダ）。
/// renderLib() がデータ到着前・画面への新規エントリ時にのみ render() へ渡す
/// （view/per は localStorage 記憶から即座に読めるためネットワーク待ちなしで組める）。
export function buildBooksSkeleton(deps) {
    const { el } = deps;
    const view = getView();
    const toolbar = el("div", { class: "books-toolbar" }, [
        el("div", { class: "skeleton-block skeleton-search" }),
        el("div", { class: "books-toolbar-row" }, [
            el("div", { class: "skeleton-block skeleton-chip" }),
            el("div", { class: "skeleton-block skeleton-chip" }),
        ]),
    ]);
    const items = el("div", { class: view === "grid" ? "book-grid" : "book-list" },
        buildSkeletonItems(view, deps));
    return el("div", { class: "books-screen skeleton-screen" }, [toolbar, items]);
}

// ---- books 画面本体 ---------------------------------------------------------

/// books 画面を描画する。
/// deps: { el, render, toast, route } — app.js から DOM/描画ヘルパを受け取る。
/// query: parseRoute() の query（page/q/sort）。
export async function renderBooks(uuid, query, deps, routeHash = location.hash,
                                  searchAtStart = captureSearchStart(document)) {
    const { el, render } = deps;
    // G76: 取得の間に hash が動いたら（検索を直した等）、この描画は古いので捨てる。
    const isStale = hashGuard(() => location.hash, routeHash);

    // URL の query を最優先、無ければ localStorage の記憶を使う。
    const page = Math.max(1, parseInt(query.page || "1", 10) || 1);
    const q = query.q || "";
    const sort = SORT_VALUES.has(query.sort) ? query.sort : getSort();
    const order = ORDER_VALUES.has(query.order) ? query.order : getOrder(sort);
    const per = getPer();
    const view = getView();
    const scrollMode = getScrollMode();
    // browse（ファセット ドリルダウン）選択。URL の g/a/s から読む。
    const sel = browseSelection(query);
    const currentBrowse = browseConstraints(sel);
    // sort/order は記憶に同期（URL で来た値を次回既定にする）。
    setSort(sort);
    setOrder(order);

    let data;
    // G76: 検索のエラー（正規表現が読めない等）は投げずに文で受け、検索欄の下に出す（一覧は空）。
    let searchError = null;
    let searchErrorCode = null;
    try {
        ({ data, searchError, searchErrorCode } =
            await loadBooksPage(uuid, { q, sort, order, page, per, browse: currentBrowse }));
    } catch (e) {
        // 古い描画のエラーは出さない（新しい描画が画面を持っている）。
        if (isStale()) return;
        // 混雑で今の画面を残すとき（openLibraryRoute が受ける）は、続きの読み込みと表紙の取得も残す。
        if (isBusyError(e) && shownScreenFor(uuid)) throw e;
        // G76: observer は取得の後で切るようにしたので、描かずに抜けるここでも切る（今までどおり）。
        resetInfiniteScroll();
        coverLoader.cancelAll();
        // 404 = 閲覧中に Mac 側でこのライブラリの配信が OFF にされた。
        // （ページャ/検索/ソート操作の再取得でも起こりうる）一覧へフォールバックする。
        if (e && e.status === 404 && typeof deps.onLibraryUnshared === "function") {
            deps.onLibraryUnshared();
            return;
        }
        throw e;
    }
    // G8b: ライブ同期。現在ライブラリの変更を ~250ms デバウンスで現在ビュー全体に反映する。
    // onAuthLost はリロードを試み、既存 api() の 401→片付け（session-reset.js）＋#/pair 導線に流す。
    // G76: 古い応答（取得の間に hash が動いた）は描かない。
    if (isStale()) return;
    // G76 (smoke 4-3): 取得の間に検索欄で変換が始まっていたら、ここで描くと欄が作り直されて
    // 変換が途切れる（ライブ同期・リサイズ・前の検索の到着のどれでも）。描かずに保留し、
    // 変換が終わった後に欄の側で解く（settledSearchAction）。
    if (holdRedrawWhileComposing(document)) return;
    // 描画をやり直すので、前回の無限スクロール observer は必ず切る（リーク防止）。
    // G76: 描くと決めた後で切る（保留の間は古い画面の無限スクロールを生かしておく）。
    resetInfiniteScroll();
    // 前の描画の表紙の取得も同じ時点で止める（キャッシュにある表紙は新しい画面で同期に出る）。
    coverLoader.cancelAll();
    // G76: 検索の打ち切りのあとは、同じ重い検索を通知のたびにかけ直さないようライブ同期を止める。
    // 文字を直して検索し直すと、次の描画でまた始まる。
    if (keepsLiveSync(searchErrorCode, enterFacetSearch(uuid, q))) {
        startLiveSync(uuid, {
            // G76 (smoke 4-3): 今の画面の検索欄が IME 変換中なら描き直さず、欄に保留の印を付ける。
            // 印はその欄の compositionend → デバウンスの後（settledSearchAction）で解く。
            onReload: makeReloadHandler(document, () => deps.route()),
            onAuthLost: () => deps.route(),
        });
    } else {
        stopLiveSync();
    }
    const items = Array.isArray(data.items) ? data.items : [];
    const total = data.total ?? 0;
    const perPage = data.perPage ?? per;
    const totalPages = Math.max(1, Math.ceil(total / Math.max(1, perPage)));

    // 狭幅 column stepper の現在地（0=ジャンル/1=作者/2=シリーズ/3=結果）。
    const narrowColumn = view === "column" && isNarrow();
    let step = Math.max(0, Math.min(3, parseInt(query.step || "0", 10) || 0));

    // browse 選択を navigate に載せ直すための共通フィールド（g/a/s）。
    // 狭幅 column のときは step も維持（ページ送り・検索・ソートで現在地を保つ）。
    const selParams = { g: sel.genre, a: sel.author, s: sel.series };
    if (narrowColumn) selParams.step = step;

    // URL が範囲外ページを指していたら最終ページへ寄せる（リロード耐性）。
    if (page > totalPages && total > 0) {
        navigate(uuid, { page: totalPages, q, sort, order, ...selParams });
        return;
    }

    const root = el("div", { class: "books-screen" });
    // 列の値は、同じ条件の列が混雑で断られたときに前の画面から引き継ぐ。
    const previousFacets = shownScreenFor(uuid)?.facets;
    const screen = { uuid, root, facets: new Map(), requestedQ: null };

    // --- ツールバー（検索・ソート・表示切替） ---
    const search = buildSearchInput(el, q);
    // 300ms デバウンス。検索でページを 1 にリセット。
    // navigate() は DOM（検索 input 含む）を作り直すため、IME 変換中に発火すると
    // focus と未確定の変換が破棄され、日本語入力が確定前に中断される。
    // → compositionstart〜compositionend の間は発火させず、確定時に拾う。
    // G76 (smoke 4-3): 変換中の印はこの欄の dataset に置く（ライブ同期の onReload が
    // 今の画面の欄から読む。liveReloadAction）。欄が作り直されれば印も一緒に消える。
    let searchTimer = null;
    const scheduleSearch = () => {
        if (searchTimer) clearTimeout(searchTimer);
        searchTimer = setTimeout(() => {
            searchTimer = null;
            runSettledSearch({
                search,
                // 描き直しが断られて残した画面では、描いた語でなく最後に頼んだ語と比べる。
                q: shownScreen === screen && screen.requestedQ !== null ? screen.requestedQ : q,
                getHash: () => location.hash,
                navigate: (value) => navigate(uuid, { page: 1, q: value, sort, order, ...selParams }),
                route: () => deps.route(),
            });
        }, 300);
    };
    attachSearchComposition(search, scheduleSearch);

    const sortSelect = el("select", { class: "books-sort", "aria-label": t("並び替え") },
        SORT_OPTIONS.map((o) =>
            el("option", { value: o.value, selected: o.value === sort, text: o.label })));
    sortSelect.addEventListener("change", () => {
        const s = sortSelect.value;
        setSort(s);
        // キー変更時はそのキーの自然な既定方向に戻す（記憶も更新）。
        const o = DEFAULT_ORDER[s] || "asc";
        setOrder(o);
        navigate(uuid, { page: 1, q, sort: s, order: o, ...selParams });
    });

    // 昇順/降順トグル。現在方向を表示し、押すと反転する。
    const orderBtn = el("button", {
        type: "button", class: "books-ordertoggle",
        "aria-label": order === "asc" ? t("降順に切替") : t("昇順に切替"),
        title: order === "asc" ? t("昇順（押すと降順）") : t("降順（押すと昇順）"),
        text: order === "asc" ? t("↑ 昇順") : t("↓ 降順"),
    });
    orderBtn.addEventListener("click", () => {
        const o = order === "asc" ? "desc" : "asc";
        setOrder(o);
        navigate(uuid, { page: 1, q, sort, order: o, ...selParams });
    });

    // 表示モード切替（リスト / グリッド / カラム）のセグメント コントロール。
    const makeSegBtn = (mode, label, display, icon) => {
        const btn = el("button", {
            type: "button",
            class: mode === view ? "seg-btn sel" : "seg-btn",
            "aria-pressed": mode === view ? "true" : "false",
            "aria-label": display,
            title: display,
        }, icon ? [icon] : [label]);
        btn.addEventListener("click", () => {
            // 切り替えが断られて前の表示が残っている間だけは、元の表示に戻す操作も受ける。
            const kept = shownScreen === screen && screen.requestedQ !== null;
            if (mode === view && !(kept && mode !== getView())) return;
            setView(mode);
            // 表示モードを切り替えたら browse（ファセット）選択と step を破棄して
            // page 1 から開始する（カラムのドリルダウンを list/grid に持ち越さない）。
            navigate(uuid, { page: 1, q, sort, order });
            // view は localStorage 管理で URL hash に乗らないため、hash が変わらない
            // （ファセット未選択時など）と navigate 経由の hashchange が起きず再描画されない
            // ＝ビュー切替が効かない（重大バグ）。明示 route() で必ず反映する。
            deps.route();
        });
        return btn;
    };
    const viewSeg = el("div", { class: "seg", role: "group", "aria-label": t("表示モード") }, [
        makeSegBtn("grid", t("グリッド"), t("グリッド表示"), gridIconSVG()),
        makeSegBtn("list", t("リスト"), t("リスト表示"), listIconSVG()),
        makeSegBtn("column", t("カラム"), t("カラム表示"), columnIconSVG()),
    ]);

    // 件数セレクタ（50/100/200/無限）。無限スクロールのモード選択もここに統合する。
    // 現在値: 無限モードなら "infinite"、ページ表示なら現在の per（数値）。
    // ツールバー行に常設し、無限モードでも見えるようにする（戻れるように）。
    const perScrollSelect = el("select", { class: "pager-per books-perscroll", "aria-label": t("表示件数 / スクロール") },
        [
            ...PER_OPTIONS.map((n) =>
                el("option", { value: String(n), selected: scrollMode !== "infinite" && n === per, text: t("{n}件", { n }) })),
            el("option", { value: "infinite", selected: scrollMode === "infinite", text: t("無限") }),
        ]);
    perScrollSelect.addEventListener("change", () => {
        const v = perScrollSelect.value;
        if (v === "infinite") {
            setScrollMode("infinite");
        } else {
            setScrollMode("paged");
            setPer(parseInt(v, 10));
        }
        // per/scrollMode は localStorage 記憶で URL に載らない。hashchange が起きない場合に
        // 備えて navigate（page 1 へ）＋ route() で確実に再評価・再描画する。
        navigate(uuid, { page: 1, q, sort, order, ...selParams });
        deps.route();
    });

    // G76: 検索のエラーの行（検索欄のすぐ下）。文はサーバが Accept-Language で訳したものをそのまま出す。
    // 直して検索し直すと画面ごと描き直されるので、エラーが無くなれば行も消える。
    const toolbarChildren = [search];
    if (searchError) {
        toolbarChildren.push(el("div", {
            class: "books-search-error", role: "alert", id: "books-search-error", text: searchError,
        }));
        search.setAttribute("aria-invalid", "true");
        search.setAttribute("aria-describedby", "books-search-error");
    }
    toolbarChildren.push(
        el("div", { class: "books-toolbar-row" }, [sortSelect, orderBtn, viewSeg, perScrollSelect]));
    root.append(el("div", { class: "books-toolbar" }, toolbarChildren));

    // G76: render() は検索欄を作り直す。打っている途中（フォーカス中）なら文字・キャレット・
    // フォーカスを新しい欄へ移し、取得の間に打ち足していたら検索をかけ直す。
    // 別の検索へ移る描画（履歴の「戻る」など）で打っていなければ、行き先の語を採る（searchCarryPlan）。
    const renderKeepingSearch = () => renderKeepingSearchInput({
        doc: document, start: searchAtStart, destQ: q, input: search,
        render: () => {
            render(t("ライブラリ"), root, { showBack: true });
            shownScreen = screen;
        },
        schedule: scheduleSearch,
    });

    // --- 狭幅 column: フルスクリーン stepper（1 列ずつ → 結果） ---
    if (narrowColumn && step < 3) {
        // 値選択 → そのレベルを設定し step を 1 つ進めて navigate。
        const onPickNarrow = (columnIdx, value) => {
            const sp = selParamsWithLevel(sel, columnIdx, value);
            navigate(uuid, {
                page: 1, q, sort, order, ...sp, step: columnIdx + 1,
            });
        };
        root.append(renderStepperBar(uuid, { sel, step, q, sort, order, deps }));
        root.append(el("div", { class: "columns stepper" }, [
            buildFacetColumn(uuid, step, {
                sel, q, deps, onPick: onPickNarrow, searchError, facets: screen.facets, previousFacets,
            }),
        ]));
        renderKeepingSearch();
        return;
    }

    // --- カラム（ファセット）エリア ---
    if (narrowColumn) {
        // step === 3: 結果リスト（「‹ 戻る」で step 2 へ）。
        root.append(stepBackBar(uuid, { ...selParams, page: 1, q, sort, order, step: 2 }, deps));
    } else if (view === "column") {
        // wide（iPad/PC）: Task 3 の横並び 3 列。
        root.append(renderColumns(uuid, {
            sel, q, deps, searchError, facets: screen.facets, previousFacets,
        }));
    }

    // 無限スクロール時は本体（list/grid）を結果として扱い、ページャは出さない。
    const infinite = scrollMode === "infinite";

    // --- 件数 + ページャ（上）。無限スクロールでは件数だけ出す（ページ送りは隠す）。---
    const pagerStep = narrowColumn ? step : undefined;
    if (searchError) {
        // 検索のエラー: 件数・ページャ・「該当する本がありません。」は出さない（文は検索欄の下）。
    } else if (infinite) {
        root.append(el("div", { class: "pager pager-countonly" }, [
            el("span", { class: "pager-info", text: t("全{count}冊", { count: total }) }),
        ]));
    } else {
        root.append(pager(uuid, { page, totalPages, total, perPage, q, sort, order, sel, step: pagerStep, deps }));
    }

    // --- 本体（list / grid / column）。column モードの結果はリスト表示。 ---
    // 結果コンテナの参照を保持（無限スクロールで次ページを追記する先）。
    let resultContainer = null;
    if (searchError) {
        // 一覧は空のまま。
    } else if (items.length === 0) {
        root.append(el("div", { class: "empty" },
            q ? t("該当する本がありません。") : t("このライブラリには本がありません。")));
    } else if (view === "grid") {
        resultContainer = gridView(uuid, items, deps);
        root.append(resultContainer);
    } else {
        resultContainer = listView(uuid, items, deps);
        root.append(resultContainer);
    }

    if (infinite && resultContainer) {
        // 無限スクロール: 末尾のセンチネルが見えたら次ページを取得して追記する。
        // loadedPage は描画済みの最終ページ（=今描いた page）から開始。
        setupInfiniteScroll(root, resultContainer, deps, {
            uuid, q, sort, order, per, browse: currentBrowse,
            view, loadedPage: page, totalPages,
        });
    } else if (items.length > 0) {
        // ページ表示: 下にもページャを置く。
        root.append(pager(uuid, { page, totalPages, total, perPage, q, sort, order, sel, step: pagerStep, deps }));
    }

    renderKeepingSearch();
    restoreListScrollIfPending(location.hash); // D5: リーダーから同一一覧へ戻ったとき位置を復元
}

// ---- 無限スクロール ---------------------------------------------------------

/// 結果コンテナへ次ページを順次追記する仕組みを設定する。
/// root: 画面ルート（センチネル/インジケータの設置先）。container: 追記先（list/grid）。
/// state: { uuid,q,sort,order,per,browse,view,loadedPage,totalPages }。
function setupInfiniteScroll(root, container, deps, state) {
    const { el } = deps;
    let { loadedPage } = state;
    const { totalPages } = state;
    let loading = false;

    // 末尾インジケータ + センチネル（observe 対象）。
    const status = el("div", { class: "inf-status" });
    const sentinel = el("div", { class: "inf-sentinel", "aria-hidden": "true" });
    root.append(status);
    root.append(sentinel);

    // 全ページ読み込み済みなら observer 不要。
    if (loadedPage >= totalPages) return;

    const loadNext = async () => {
        if (loading || loadedPage >= totalPages) return;
        loading = true;
        status.textContent = "";
        status.classList.remove("inf-error");
        // G17 Pack B: 「読み込み中…」テキストの代わりに、追記される見込みの数件分だけ
        // container 末尾にスケルトンを仮置きする（最終レイアウト準拠・shimmer 付き）。
        const skeletonNodes = appendSkeletonItems(container, state.view, deps, 3);
        try {
            const next = loadedPage + 1;
            const data = await fetchBooksPage(state.uuid, {
                q: state.q, sort: state.sort, order: state.order,
                page: next, per: state.per, browse: state.browse,
            });
            const newItems = Array.isArray(data.items) ? data.items : [];
            removeSkeletonNodes(skeletonNodes);
            appendItems(container, state.uuid, newItems, state.view, deps);
            loadedPage = next;
            if (loadedPage >= totalPages) {
                resetInfiniteScroll();   // 完了。observe を止める。
            }
        } catch (e) {
            removeSkeletonNodes(skeletonNodes);
            if (e?.locked) {
                // 施錠された: 再試行しても通らないので止め、描き直しの入口から解錠の画面へ移す。
                // 画面を離れた後に届いたときは何もしない。
                if (root.isConnected) {
                    resetInfiniteScroll();
                    deps.route();
                }
                return;
            }
            // エラー時は停止し、タップで再試行できるようにする。
            status.textContent = nextPageErrorText(e);
            status.classList.add("inf-error");
            status.onclick = () => { status.onclick = null; loadNext(); };
        } finally {
            loading = false;
        }
    };

    infObserver = new IntersectionObserver((entries) => {
        for (const entry of entries) {
            if (entry.isIntersecting) { loadNext(); break; }
        }
    }, { rootMargin: "400px 0px" });
    infObserver.observe(sentinel);
}

// ---- 表紙マテリアライズ（G17 Pack A） ----------------------------------------
// グリッド/リストの表紙 <img> が decode 完了した時点で、CSS 側の `.cover-ready`
// クラスを付与しフェード＋わずかなスケールイン（style.css の .cover-materialize /
// .cover-ready、reduced-motion では即表示に無効化）させる。decode() 非対応環境や
// デコード失敗（画像破損・404 等）でも表紙自体は既に src で読み込まれているため、
// 即座に .cover-ready を付けて表示を止めない（フォールバック必須）。
function materializeCover(img) {
    img.classList.add("cover-materialize");
    const reveal = () => img.classList.add("cover-ready");
    if (typeof img.decode === "function") {
        try { img.decode().then(reveal, reveal); } catch { reveal(); }
    } else {
        reveal();
    }
}

// ---- list 表示 --------------------------------------------------------------

function listView(uuid, items, deps) {
    const { el } = deps;
    const list = el("div", { class: "book-list" });
    for (const book of items) {
        const meta = [];
        const sl = seriesLabel(book);
        if (sl) meta.push(el("span", { class: "book-series" }, [
            el("button", {
                type: "button", class: "series-link", text: book.series,
                "aria-label": t("シリーズ「{series}」で絞り込み", { series: book.series }),
                onClick: (ev) => {
                    ev.stopPropagation();
                    seriesDrilldown(uuid, book.series, deps);
                },
            }),
            volumeLabel(book.volume) !== null
                ? el("span", { text: t(" 第{vol}巻", { vol: volumeLabel(book.volume) }) })
                : null,
        ]));
        const pl = progressLabel(book);
        if (pl) meta.push(el("span", { class: "book-progress", text: pl }));

        const right = [];
        if (book.unseen) right.push(el("span", { class: "unseen-dot", title: t("未読"), "aria-label": t("未読") }));
        if (book.rating > 0) right.push(el("span", { class: "book-rating", "aria-label": t("星{n}", { n: book.rating, count: book.rating }), text: "★".repeat(book.rating) }));

        // 4.2c: list 行にも小さな表紙サムネ（遅延読み込み・縮小・キャッシュ）。表紙なしはプレースホルダ。
        const thumb = coverImage(uuid, book, 120, { class: "book-row-thumb", decoding: "async", alt: "" })
            || el("div", { class: "book-row-thumb book-row-thumb-empty" });
        const row = el("button", {
            type: "button", class: "book-row",
            onClick: () => openDetail(uuid, book, deps),
        }, [
            thumb,
            el("div", { class: "book-row-main" }, [
                el("div", { class: "book-title", text: book.title || t("(無題)") }),
                meta.length ? el("div", { class: "book-meta" }, meta) : null,
            ]),
            right.length ? el("div", { class: "book-row-side" }, right) : null,
        ]);
        list.append(row);
    }
    return list;
}

// ---- grid 表示 --------------------------------------------------------------

function gridView(uuid, items, deps) {
    const { el } = deps;
    const grid = el("div", { class: "book-grid" });
    for (const book of items) {
        // 表紙なし: タイトル文字のプレースホルダ枠。
        const cover = coverImage(uuid, book, 320, {
            class: "grid-cover", decoding: "async", alt: book.title || "", draggable: "false",
        }) || el("div", { class: "grid-cover grid-cover-empty" },
            [el("span", { class: "grid-cover-text", text: book.title || t("(無題)") })]);
        const badges = [];
        if (book.unseen) badges.push(el("span", { class: "grid-unseen", "aria-label": t("未読") }));
        const tile = el("button", {
            type: "button", class: "book-tile",
            onClick: () => openDetail(uuid, book, deps),
        }, [
            el("div", { class: "grid-cover-wrap" }, [cover, ...badges]),
            el("div", { class: "grid-title", text: book.title || t("(無題)") }),
        ]);
        grid.append(tile);
    }
    return grid;
}

// ---- カラム（ファセット ドリルダウン）表示 ----------------------------------
// wide（iPad/PC）: ジャンル → 作者 → シリーズ の列を横並びで表示し、上位の選択が
// 下位の候補を絞り込む。各列の先頭は「すべて」（そのレベルの選択解除）。
// 値クリックでそのレベルを設定し下位をクリア → navigate(g/a/s) → route 再描画。
//
// 非同期: 各列の候補はサーバ取得。まずプレースホルダ枠を返し、fetch 完了後に中身を
// 差し込む（レンダリングはブロックしない）。連打時の競合は「最新 navigate が勝つ」で
// 吸収する（route 再描画で全体が作り直されるため）。

/// browse 選択 { genre, author, series } に対し、指定レベルより「厳密に上位」だけの
/// 制約配列を返す（その列の候補を絞るための upper constraints）。
function upperConstraintsFor(columnIdx, sel) {
    const out = [];
    for (let i = 0; i < columnIdx; i++) {
        const lv = BROWSE_LEVELS[i];
        const v = sel[lv.column];
        if (v) out.push({ column: lv.column, value: v });
    }
    return out;
}

/// レベル選択を更新した browse パラメータ（g/a/s）を作る。
/// 指定レベルに value を設定し、それより下位はすべてクリアする。
/// value が "" のときはそのレベルもクリア（=「すべて」）。
function selParamsWithLevel(sel, columnIdx, value) {
    const next = { genre: "", author: "", series: "" };
    for (let i = 0; i < columnIdx; i++) {
        const c = BROWSE_LEVELS[i].column;
        next[c] = sel[c] || "";
    }
    if (value) next[BROWSE_LEVELS[columnIdx].column] = value;
    return { g: next.genre, a: next.author, s: next.series };
}

/// 1 列分の DOM を構築する（Task 4 のフルスクリーン stepper でも再利用可能）。
/// columnIdx: BROWSE_LEVELS のインデックス。sel: 現在選択。q: 検索語。
/// onPick(value): 値選択時の遷移ハンドラ（""=すべて）。
/// facets: この画面の列の値の控え。previousFacets: 前の画面の控え（無ければ undefined）。
/// 返り値はすぐ返る列要素。候補は非同期に fetch して差し込む。
function buildFacetColumn(uuid, columnIdx, {
    sel, q, deps, onPick, searchError = null, facets, previousFacets,
}) {
    const { el } = deps;
    const lv = BROWSE_LEVELS[columnIdx];
    const selectedValue = sel[lv.column] || "";

    const listEl = el("div", { class: "col-list" });
    const countEl = el("span", { class: "col-count" });
    const header = el("div", { class: "col-h" }, [
        el("span", { class: "col-label", text: lv.label }),
        countEl,
    ]);

    // 先頭「すべて」項目。
    const allItem = el("button", {
        type: "button",
        class: selectedValue ? "col-item all" : "col-item all sel",
        onClick: () => onPick(columnIdx, ""),
    }, [t("すべて")]);
    listEl.append(allItem);

    // ローディング プレースホルダ。
    const loading = el("div", { class: "col-loading", text: "…" });
    listEl.append(loading);

    const upper = upperConstraintsFor(columnIdx, sel);
    const key = JSON.stringify([q, upper]);
    const showValues = (values) => {
        facets.set(columnIdx, { key, values });
        loading.remove();
        const arr = Array.isArray(values) ? values : [];
        countEl.textContent = String(arr.length);
        for (const value of arr) {
            if (value === null || value === undefined || value === "") continue;
            const isSel = value === selectedValue;
            listEl.append(el("button", {
                type: "button",
                class: isSel ? "col-item sel" : "col-item",
                onClick: () => onPick(columnIdx, value),
            }, [String(value)]));
        }
    };
    const load = () => fetchFacet(uuid, lv.column, { browse: upper, q })
        .then(showValues)
        .catch((e) => {
            noteFacetFailure(uuid, q, e);
            if (isBusyError(e)) {
                const previous = previousFacets?.get(columnIdx);
                if (previous && previous.key === key) { showValues(previous.values); return; }
                const retry = el("button", {
                    type: "button", class: "col-item col-retry", text: t("再試行"),
                    onClick: () => { retry.remove(); loading.textContent = "…"; load(); },
                });
                listEl.append(retry);
            }
            // G76: 検索のエラーは、同じ文が検索欄の下に出ていれば列には出さない。一覧は取れて
            // 列だけ失敗した（上の列の選択だけで広く探して時間切れ等）ときは列にサーバの文を出す。
            showFacetError(loading, e, searchError);
        });
    load();

    return el("div", { class: "col" }, [header, listEl]);
}

/// wide のカラム エリア全体（横並び 3 列）を構築する。
function renderColumns(uuid, { sel, q, deps, searchError = null, facets, previousFacets }) {
    const { el } = deps;
    // 値選択 → navigate（最新が勝つ）。レベル設定で下位をクリア、ページは 1 に戻す。
    // navigate で hash の g/a/s が変わる（=hashchange→route 再描画）。検索/ソートと同様、
    // 明示 route() は呼ばない（既に「すべて」を再選択した等で hash が変わらない場合は no-op）。
    const onPick = (columnIdx, value) => {
        const sp = selParamsWithLevel(sel, columnIdx, value);
        navigate(uuid, { page: 1, q, sort: getSort(), order: getOrder(getSort()), ...sp });
    };
    const cols = BROWSE_LEVELS.map((_lv, idx) =>
        buildFacetColumn(uuid, idx, { sel, q, deps, onPick, searchError, facets, previousFacets }));
    return el("div", { class: "columns" }, cols);
}

// ---- 狭幅 column stepper（フルスクリーン 1 列ずつ） --------------------------
// iPhone 幅では 3 列を一度に出さず、ジャンル → 作者 → シリーズ → 結果 と 1 画面ずつ
// 進める。上部に「‹ 戻る」（step>0 で有効）とパンくず（各レベルの選択値 / すべて /
// 未到達ラベル）を置き、パンくずタップで任意のレベルへジャンプできる。

/// 「‹ 戻る」のみのバー（step→指定 step へ navigate）。step===3 の結果画面で使う。
function stepBackBar(uuid, navState, deps) {
    const { el } = deps;
    const back = el("button", {
        type: "button", class: "icon-btn step-back", text: t("‹ 戻る"),
        "aria-label": t("前のステップに戻る"),
        onClick: () => navigate(uuid, navState),
    });
    return el("div", { class: "stepper-bar" }, [back]);
}

/// stepper の上部バー（戻る + パンくず）。step は現在地（0..2）。
function renderStepperBar(uuid, { sel, step, q, sort, order, deps }) {
    const { el } = deps;
    const selParams = { g: sel.genre, a: sel.author, s: sel.series };

    // 戻る（step>0 のとき 1 つ前へ）。
    const back = step > 0
        ? el("button", {
            type: "button", class: "icon-btn step-back", text: t("‹ 戻る"),
            "aria-label": t("前のステップに戻る"),
            onClick: () => navigate(uuid, { page: 1, q, sort, order, ...selParams, step: step - 1 }),
        })
        : null;

    // パンくず（ジャンル ▸ 作者 ▸ シリーズ）。各レベル: 選択済み=値 / 通過済みで未選択=
    // 「すべて」/ 未到達=ラベル。タップでそのレベルへジャンプ（step を合わせる）。
    const crumbs = [];
    for (let i = 0; i < BROWSE_LEVELS.length; i++) {
        const lv = BROWSE_LEVELS[i];
        const value = sel[lv.column] || "";
        let text;
        if (value) text = value;            // 選択済み
        else if (i < step) text = t("すべて");  // 通過済みで未選択（=すべて）
        else text = lv.label;               // 未到達（プレーンなラベル）
        const cls = i === step ? "crumb cur" : "crumb step";
        crumbs.push(el("button", {
            type: "button", class: cls,
            "aria-current": i === step ? "step" : null,
            onClick: () => navigate(uuid, { page: 1, q, sort, order, ...selParams, step: i }),
            text,
        }));
        if (i < BROWSE_LEVELS.length - 1) {
            crumbs.push(el("span", { class: "crumb-sep", text: "▸", "aria-hidden": "true" }));
        }
    }

    return el("div", { class: "stepper-bar" }, [
        back,
        el("nav", { class: "crumbs", "aria-label": t("ステップ") }, crumbs),
    ]);
}

// ---- ページャ ---------------------------------------------------------------

function pager(uuid, { page, totalPages, total, perPage, q, sort, order, sel, step, deps }) {
    const { el } = deps;
    // browse 選択を navigate に載せ直す（ページ送り・per 変更で消さない）。
    // 狭幅 column の結果（step===3）ではページ送りでも step を保つ。
    const selParams = sel ? { g: sel.genre, a: sel.author, s: sel.series } : {};
    if (step != null) selParams.step = step;
    const prev = el("button", {
        type: "button", class: "pager-btn", text: t("‹ 前"),
        disabled: page <= 1,
        onClick: () => navigate(uuid, { page: page - 1, q, sort, order, ...selParams }),
    });
    const next = el("button", {
        type: "button", class: "pager-btn", text: t("次 ›"),
        disabled: page >= totalPages,
        onClick: () => navigate(uuid, { page: page + 1, q, sort, order, ...selParams }),
    });

    // per/scroll セレクタはツールバー行へ移設済み（無限モードでも見えるように常設）。
    // ページャは前後送り＋件数表示のみを担う。
    return el("div", { class: "pager" }, [
        prev,
        el("span", { class: "pager-info", text: t("{page} / 全{pages}（{count}冊）", { page, pages: totalPages, count: total }) }),
        next,
    ]);
}

// ---- 詳細モーダル -----------------------------------------------------------

function openDetail(uuid, book, deps) {
    const { el, appEl } = deps;
    const overlay = el("div", { class: "modal-overlay" });
    // 背景タップ / 閉じるボタン / hashchange（戻りスワイプ等）いずれでも overlay を確実に除去する。
    function onHashChange() { close(); }
    function close() {
        coverLoader.detach(coverEl);
        overlay.remove();
        window.removeEventListener("hashchange", onHashChange);
    }
    window.addEventListener("hashchange", onHashChange);
    overlay.addEventListener("click", (ev) => { if (ev.target === overlay) close(); });

    const coverEl = coverImage(uuid, book, 320,
        { class: "detail-cover", alt: book.title || "", decoding: "async" }, { keep: true })
        || el("div", { class: "detail-cover detail-cover-empty" },
            [el("span", { class: "grid-cover-text", text: book.title || t("(無題)") })]);

    const rows = [];
    const addRow = (label, value) => {
        if (value === null || value === undefined || value === "") return;
        rows.push(el("div", { class: "detail-row" }, [
            el("span", { class: "detail-label", text: label }),
            el("span", { class: "detail-value", text: String(value) }),
        ]));
    };
    if (book.author) addRow(t("著者"), book.author);
    if (book.series) {
        rows.push(el("div", { class: "detail-row" }, [
            el("span", { class: "detail-label", text: t("シリーズ") }),
            el("button", {
                type: "button", class: "series-link", text: seriesLabel(book) || book.series,
                onClick: () => { close(); seriesDrilldown(uuid, book.series, deps); },
            }),
        ]));
    }
    if (book.rating > 0) addRow(t("評価"), "★".repeat(book.rating));
    const pl = progressLabel(book);
    if (pl) addRow(t("進行"), pl);
    else if (book.pages) addRow(t("ページ数"), book.pages);
    if (book.dateAdded) addRow(t("追加日"), formatDate(book.dateAdded));
    if (book.lastReadAt) addRow(t("最終読書"), formatDate(book.lastReadAt));

    const lastUi = (book.lastPage != null && book.lastPage > 0) ? book.lastPage + 1 : null;
    // G26 Codex Important #1: restart=true は「読みかけの本で『最初から』を選んだ」＝保存済み
    // 位置を捨てるという明示の意思。サーバの打ち切りゲートはこの意思がないと後退書き込みを
    // 無視するので、リーダーへ URL で引き継ぐ。**「開く」（未読・lastUi なし）には付けない** —
    // p=1 は単に 1 ページ目でもあるため、ページ 1 の表示から意思を推測してはいけない。
    const openAt = (ui, restart = false) => {
        // 開いた時点の（絞り込み・並び順込みの）一覧 hash を from= に積んで、
        // リーダー側の「戻る」がこの一覧状態へ戻れるようにする（G17 T2）。
        const fromHash = location.hash;
        saveListScroll(fromHash); // D5: 戻ったとき復元するため現在のスクロール位置を保存
        close();
        const restartQ = restart ? "&restart=1" : "";
        location.hash = `#/lib/${encodeURIComponent(uuid)}/read/${book.id}?p=${ui}${restartQ}&from=${encodeURIComponent(fromHash)}`;
    };
    // G54-S3d: 「続きから／最初から」の 2 択（zip は lastPage、テキスト EPUB は保存位置で出す・下の manifest 参照）。
    const resumeActions = (resumeUi) => [
        el("button", { type: "button", class: "btn-primary", text: t("続きから読む"), onClick: () => openAt(resumeUi) }),
        el("button", { type: "button", class: "btn-secondary", text: t("最初から"), onClick: () => openAt(1, true) }),
        el("button", { type: "button", class: "btn-secondary", text: t("閉じる"), onClick: close }),
    ];
    const openActions = () => [
        el("button", { type: "button", class: "btn-primary", text: t("開く"), onClick: () => openAt(1) }),
        el("button", { type: "button", class: "btn-secondary", text: t("閉じる"), onClick: close }),
    ];
    const actionsEl = el("div", { class: "modal-actions" }, lastUi ? resumeActions(lastUi) : openActions());

    const modal = el("div", { class: "modal detail-modal", role: "dialog", "aria-label": t("本の詳細") }, [
        el("div", { class: "detail-header" }, [
            coverEl,
            el("div", { class: "detail-headinfo" }, [
                el("h2", { class: "detail-title", text: book.title || t("(無題)") }),
                book.author ? el("p", { class: "detail-author", text: book.author }) : null,
            ]),
        ]),
        rows.length ? el("div", { class: "detail-rows" }, rows) : null,
        actionsEl,
    ]);
    overlay.append(modal);
    // #app 配下に置く（modal-overlay は position:fixed なのでビューポート基準のまま）。
    // route() 遷移時に既存の clear 機構でも除去され、上の hashchange ハンドラと二重に安全。
    appEl().append(overlay);

    // G54-S3d: テキスト EPUB は位置をページ番号で持たないので、manifest の保存位置で訊く
    // （Mac の EPUBResumePrompt と同じ意味: 位置が無い・本の先頭なら訊かない）。画像本 EPUB は format が
    // "epub" でない（ページ経路）ので lastPage の選択肢のまま。取れるまで・取れなかったときは今の選択肢のまま
    // （押せば従来どおり黙って続きから開く）。テキスト EPUB の「続きから」は p を見ないので p=1 でよい。
    if (isEPUBFilename(book.filename)) {
        fetchManifest(uuid, book.id).then((m) => {
            if (!overlay.isConnected || !m || m.format !== "epub") return;
            actionsEl.replaceChildren(...(offersEPUBResume(m.epubLocator) ? resumeActions(1) : openActions()));
        }).catch(() => {});
    }
}

/// ISO8601 日付文字列 → ローカル日付（YYYY/MM/DD）。失敗時は元文字列。
function formatDate(s) {
    const d = new Date(s);
    if (isNaN(d.getTime())) return s;
    const y = d.getFullYear();
    const m = String(d.getMonth() + 1).padStart(2, "0");
    const day = String(d.getDate()).padStart(2, "0");
    return `${y}/${m}/${day}`;
}

// ---- シリーズドリルダウン（contains 近似 + sort=series） ----------------------
// 注: 厳密な series= フィルタ API は 4.4 候補。現状は検索ボックスにシリーズ名を入れ、
//     sort=series に切替える近似で代替する（contains 検索なので部分一致を含みうる）。
function seriesDrilldown(uuid, series, deps) {
    setSort("series");
    setOrder("asc");
    navigate(uuid, { page: 1, q: series || "", sort: "series", order: "asc" });
}

// ---- URL 遷移（状態を hash に反映） ------------------------------------------

/// books 画面の状態を hash に書き込んで遷移する。
/// 空の q・既定値（sort=title / order=sort の自然既定）は URL に載せない（短く保つ）。
/// browse 選択（g/a/s = ジャンル/作者/シリーズ）は値があるときだけ載せる。
export function buildBooksHash(uuid, { page = 1, q = "", sort = "title", order, g = "", a = "", s = "", step } = {}) {
    const params = [];
    if (page && page !== 1) params.push(`page=${page}`);
    if (q) params.push(`q=${encodeURIComponent(q)}`);
    if (sort && sort !== "title") params.push(`sort=${encodeURIComponent(sort)}`);
    // order はそのキーの自然既定と異なるときだけ URL に載せる。
    if (order && order !== (DEFAULT_ORDER[sort] || "asc")) {
        params.push(`order=${encodeURIComponent(order)}`);
    }
    if (g) params.push(`g=${encodeURIComponent(g)}`);
    if (a) params.push(`a=${encodeURIComponent(a)}`);
    if (s) params.push(`s=${encodeURIComponent(s)}`);
    // step は狭幅 column stepper の現在地（0=ジャンル/1=作者/2=シリーズ/3=結果）。
    // 0 は既定なので URL に載せない（短く保つ）。
    const stepN = parseInt(step, 10);
    if (Number.isFinite(stepN) && stepN > 0) params.push(`step=${stepN}`);
    const qs = params.length ? `?${params.join("&")}` : "";
    return `#/lib/${encodeURIComponent(uuid)}${qs}`;
}

function navigate(uuid, state) {
    const before = location.hash;
    location.hash = buildBooksHash(uuid, state);
    // 断られた描き直しと同じ状態を頼み直したときは hashchange が起きないので、待たずに描き直す。
    if (busyRedraw && location.hash === before) busyRedraw.route();
}
