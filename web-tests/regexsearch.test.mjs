// SPDX-License-Identifier: MIT
// G76 Task 7: 正規表現の検索のエラー（400 {"error":{"message","code"}}）を Web が検索欄の下に出す。
// apiJSON が本文の message・code を Error に載せること、検索のエラーだけを一覧の空＋文に変え
// ほかのエラーは今のまま投げること、q の &・+・#・= などが URL と hash で保たれることを確かめる。
import { test } from "node:test";
import assert from "node:assert/strict";

globalThis.localStorage = { getItem: () => "TOKEN", setItem: () => {}, removeItem: () => {} };
globalThis.sessionStorage = { getItem: () => null, setItem: () => {}, removeItem: () => {} };

const api = await import("../Sources/LibraryServer/Resources/web/api.js");
const books = await import("../Sources/LibraryServer/Resources/web/books.js");

function stubFetch(status, body) {
    const calls = [];
    globalThis.fetch = async (url, options) => {
        calls.push({ url, options });
        return {
            ok: status >= 200 && status < 300,
            status,
            json: async () => {
                if (body === undefined) throw new SyntaxError("Unexpected end of JSON input");
                return body;
            },
        };
    };
    return calls;
}

const SIX = ["invalid_pattern", "unknown_field", "empty_pattern",
    "pattern_too_long", "search_timed_out", "path_not_allowed"];

test("apiJSON: 400 の本文の message・code を Error に載せる", async () => {
    stubFetch(400, { error: { message: "パターンが読めません: (", code: "invalid_pattern" } });
    await assert.rejects(api.apiJSON("/x"), (e) => {
        assert.equal(e.status, 400);
        assert.equal(e.code, "invalid_pattern");
        assert.equal(e.message, "パターンが読めません: (");
        return true;
    });
});

test("apiJSON: 本文が JSON でない・error が無いときは今のまま HTTP nnn", async () => {
    stubFetch(500, undefined);
    await assert.rejects(api.apiJSON("/x"), (e) => {
        assert.equal(e.status, 500);
        assert.equal(e.code, undefined);
        assert.equal(e.message, "HTTP 500");
        return true;
    });
    stubFetch(400, { other: 1 });
    await assert.rejects(api.apiJSON("/x"), (e) => e.message === "HTTP 400" && e.code === undefined);
});

test("isSearchError: 400 かつ 6 つの code のどれかだけを検索のエラーとみなす", () => {
    for (const code of SIX) {
        const e = Object.assign(new Error("m"), { status: 400, code });
        assert.equal(api.isSearchError(e), true, code);
    }
    assert.equal(api.isSearchError(Object.assign(new Error("m"), { status: 400, code: "other" })), false);
    assert.equal(api.isSearchError(Object.assign(new Error("m"), { status: 400 })), false);
    assert.equal(api.isSearchError(Object.assign(new Error("m"), { status: 403, code: "invalid_pattern" })), false);
    assert.equal(api.isSearchError(null), false);
});

const PARAMS = { q: "/a&b+c#d=e/", sort: "title", order: "asc", page: 1, per: 50, browse: [] };

test("loadBooksPage: 検索の 400 は空の一覧と文を返す（投げない）", async () => {
    stubFetch(400, { error: { message: "Unknown field: http", code: "unknown_field" } });
    const r = await books.loadBooksPage("U", PARAMS);
    assert.equal(r.searchError, "Unknown field: http");
    assert.deepEqual(r.data.items, []);
    assert.equal(r.data.total, 0);
});

test("loadBooksPage: 成功は searchError なし", async () => {
    stubFetch(200, { items: [{ id: 1 }], total: 1, perPage: 50 });
    const r = await books.loadBooksPage("U", PARAMS);
    assert.equal(r.searchError, null);
    assert.equal(r.data.total, 1);
});

test("loadBooksPage: 検索以外の 400・500・403 は今のまま投げる", async () => {
    for (const [status, body] of [[400, { error: { message: "bad", code: "other" } }],
                                  [400, { error: { message: "bad" } }],
                                  [500, undefined], [403, undefined], [404, undefined]]) {
        stubFetch(status, body);
        await assert.rejects(books.loadBooksPage("U", PARAMS), (e) => e.status === status);
    }
});

test("books の URL: q の & + # = ? % が encodeURIComponent で保たれる", async () => {
    const q = "/a&b+c#d=e?f%g/";
    const calls = stubFetch(200, { items: [], total: 0 });
    await books.loadBooksPage("U", { ...PARAMS, q });
    const url = calls[0].url;
    const m = url.match(/[?&]q=([^&]*)/);
    assert.ok(m, url);
    assert.equal(decodeURIComponent(m[1]), q);
    assert.ok(!url.includes("#"), url);
    // facets も同じ。
    const calls2 = stubFetch(200, []);
    await api.fetchFacet("U", "genre", { q });
    const m2 = calls2[0].url.match(/[?&]q=([^&]*)/);
    assert.equal(decodeURIComponent(m2[1]), q);
});

test("hash: q の & + # = ? % が buildBooksHash → 分解で保たれる", () => {
    const q = "title:/a&b+c#d=e?f%g/";
    const hash = books.buildBooksHash("U", { q });
    // app.js の parseRoute と同じ分解（最初の ? で分け、& と = で区切って decodeURIComponent）。
    const raw = hash.replace(/^#\/?/, "");
    const [, queryPart] = raw.split("?");
    const query = {};
    for (const pair of queryPart.split("&")) {
        const [k, v = ""] = pair.split("=");
        query[decodeURIComponent(k)] = decodeURIComponent(v);
    }
    assert.equal(query.q, q);
});

test("carrySearchInput: フォーカス中の検索欄の文字とキャレットを新しい欄へ移す", () => {
    let focused = false;
    let selection = null;
    const oldInput = { value: "/ab(", selectionStart: 3, selectionEnd: 4, selectionDirection: "forward" };
    const newInput = {
        value: "/ab", focus: () => { focused = true; },
        setSelectionRange: (s, e, d) => { selection = [s, e, d]; },
    };
    const doc = { activeElement: oldInput };
    const state = books.captureSearchInput(doc, () => oldInput);
    assert.ok(state);
    const changed = books.carrySearchInput(state, newInput);
    assert.equal(newInput.value, "/ab(");
    assert.equal(focused, true);
    assert.deepEqual(selection, [3, 4, "forward"]);
    assert.equal(changed, true); // 取得中に打ち足した → 呼び出し側が検索をかけ直す
});

test("captureSearchInput: 検索欄にフォーカスが無ければ何もしない", () => {
    const oldInput = { value: "x" };
    assert.equal(books.captureSearchInput({ activeElement: {} }, () => oldInput), null);
    assert.equal(books.captureSearchInput({ activeElement: oldInput }, () => null), null);
    assert.equal(books.carrySearchInput(null, { value: "x" }), false);
});

test("carrySearchInput: フォーカス中で文字が同じなら false（かけ直さない）", () => {
    let focused = false;
    const oldInput = { value: "/ab/", selectionStart: 4, selectionEnd: 4, selectionDirection: "none" };
    const newInput = { value: "/ab/", focus: () => { focused = true; }, setSelectionRange: () => {} };
    const state = books.captureSearchInput({ activeElement: oldInput }, () => oldInput);
    assert.equal(books.carrySearchInput(state, newInput), false);
    assert.equal(focused, true);
});

test("hashGuard: 取得の間に hash が動いたら古い描画とみなす", () => {
    let hash = "#/lib/U?q=%2Fa(%2F";
    const isStale = books.hashGuard(() => hash);
    assert.equal(isStale(), false);
    hash = "#/lib/U?q=%2Fa%2F";
    assert.equal(isStale(), true);
    // 開始時の hash を明示で渡せる（renderLib が route の時点の hash を渡す）。
    const isStale2 = books.hashGuard(() => hash, "#/lib/U?q=old");
    assert.equal(isStale2(), true);
    const isStale3 = books.hashGuard(() => hash, hash);
    assert.equal(isStale3(), false);
});

test("loadBooksPage: 検索のエラーの code も返す（打ち切りでライブ同期を止めるため）", async () => {
    stubFetch(400, { error: { message: "時間切れ", code: "search_timed_out" } });
    const r = await books.loadBooksPage("U", PARAMS);
    assert.equal(r.searchErrorCode, "search_timed_out");
    stubFetch(200, { items: [], total: 0 });
    assert.equal((await books.loadBooksPage("U", PARAMS)).searchErrorCode, null);
});

test("keepsLiveSync: 検索の打ち切りのときだけライブ同期を止める", () => {
    assert.equal(books.keepsLiveSync(null), true);
    assert.equal(books.keepsLiveSync("invalid_pattern"), true);
    assert.equal(books.keepsLiveSync("search_timed_out"), false);
    assert.equal(books.keepsLiveSync(null, false), true);
    assert.equal(books.keepsLiveSync(null, true), false);
});

// --- Codex review of 0.18.2 (P2): 履歴の移動（戻る）で、行き先の検索語を前の語で上書きしない ---

function fakeInput(value) {
    const input = {
        value, focused: false, selection: null,
        focus() { input.focused = true; },
        setSelectionRange(s, e, d) { input.selection = [s, e, d]; },
    };
    return input;
}

test("captureSearchStart: 描画を始めた時点の検索欄の文字と、その欄の検索語（dataset.q）を控える", () => {
    const old = { value: "/cd/x", dataset: { q: "/cd/" } };
    assert.deepEqual(books.captureSearchStart({}, () => old), { value: "/cd/x", q: "/cd/" });
    assert.equal(books.captureSearchStart({}, () => null), null);
});

test("searchCarryPlan: 別の検索へ移る描画で、取得の間に打っていなければ行き先の語を採る", () => {
    // 検索欄にフォーカスしたまま「戻る」で /cd/ → /ab/
    const plan = books.searchCarryPlan({
        kept: { value: "/cd/" }, start: { value: "/cd/", q: "/cd/" }, destQ: "/ab/",
    });
    assert.equal(plan, "adopt");
});

test("searchCarryPlan: 別の検索へ移る描画でも、取得の間に打ち足していれば移す", () => {
    const plan = books.searchCarryPlan({
        kept: { value: "/cd/x" }, start: { value: "/cd/", q: "/cd/" }, destQ: "/ab/",
    });
    assert.equal(plan, "carry");
});

test("searchCarryPlan: 同じ検索の描き直し（ライブ同期など）は今までどおり欄の文字を移す", () => {
    // まだ送っていない打ちかけ（abx）を描き直しで落とさない
    const plan = books.searchCarryPlan({
        kept: { value: "abx" }, start: { value: "abx", q: "ab" }, destQ: "ab",
    });
    assert.equal(plan, "carry");
});

test("searchCarryPlan: フォーカスが無ければ何もしない・始めに欄が無ければ今までどおり移す", () => {
    assert.equal(books.searchCarryPlan({ kept: null, start: { value: "a", q: "a" }, destQ: "b" }), "none");
    assert.equal(books.searchCarryPlan({ kept: { value: "a" }, start: null, destQ: "b" }), "carry");
});

test("keepSearchInput: adopt は行き先の語を残し、フォーカスを移してキャレットを末尾へ（かけ直さない）", () => {
    const input = fakeInput("/ab/");
    const again = books.keepSearchInput("adopt", { value: "/cd/", start: 1, end: 2, direction: "none" }, input);
    assert.equal(again, false);
    assert.equal(input.value, "/ab/");
    assert.equal(input.focused, true);
    assert.deepEqual(input.selection, [4, 4, "none"]);
});

test("keepSearchInput: adopt で文字が同じならキャレットの位置を保つ（自分の検索の到着）", () => {
    const input = fakeInput("abc");
    const again = books.keepSearchInput("adopt", { value: "abc", start: 1, end: 1, direction: "none" }, input);
    assert.equal(again, false);
    assert.deepEqual(input.selection, [1, 1, "none"]);
});

test("keepSearchInput: carry は文字を移し、変わっていればかけ直す・none は触らない", () => {
    const input = fakeInput("/ab/");
    assert.equal(books.keepSearchInput("carry", { value: "/cd/x", start: 5, end: 5, direction: "none" }, input), true);
    assert.equal(input.value, "/cd/x");
    const untouched = fakeInput("/ab/");
    assert.equal(books.keepSearchInput("none", null, untouched), false);
    assert.equal(untouched.focused, false);
});

// --- Codex review of 0.18.2 (P2): 一覧が取れて列だけ検索のエラー（時間切れ等）になったら列に文を出す ---

function searchErr(message, code = "search_timed_out") {
    return Object.assign(new Error(message), { status: 400, code });
}

test("facetErrorText: 一覧は取れて列だけ時間切れ → 列にサーバの文を出す", () => {
    const e = searchErr("検索に時間がかかりすぎました");
    assert.equal(books.facetErrorText(e, null), "検索に時間がかかりすぎました");
});

test("facetErrorText: 同じ文が検索欄の下に出ていれば列には出さない（null）", () => {
    const e = searchErr("正規表現が正しくありません: (", "invalid_pattern");
    assert.equal(books.facetErrorText(e, "正規表現が正しくありません: ("), null);
});

test("facetErrorText: 検索欄の下に別の文が出ていれば、列の文は出す", () => {
    const e = searchErr("検索に時間がかかりすぎました");
    assert.equal(books.facetErrorText(e, "別の文"), "検索に時間がかかりすぎました");
});

test("facetErrorText: 検索以外の失敗は今までどおり「読み込み失敗」", async () => {
    const e = Object.assign(new Error("HTTP 500"), { status: 500 });
    const { t } = await import("../Sources/LibraryServer/Resources/web/i18n.js");
    assert.equal(books.facetErrorText(e, null), t("読み込み失敗"));
});

// --- 配線: 描画の前後で検索欄をどう引き継ぐか・列の失敗をどう出すか ---

function fakeEl(tag, attrs = {}) {
    return { tag, ...attrs, dataset: {} };
}

test("buildSearchInput: 欄にその描画の検索語（dataset.q）を残す", () => {
    const input = books.buildSearchInput(fakeEl, "/ab/");
    assert.equal(input.value, "/ab/");
    assert.equal(input.class, "books-search");
    assert.equal(input.dataset.q, "/ab/");
});

/// 古い欄にフォーカスがある画面。render() が呼ばれると新しい欄に差し替わる。
function screenWith(oldInput) {
    const doc = { activeElement: oldInput, current: oldInput };
    doc.querySelector = () => doc.current;
    return doc;
}

test("renderKeepingSearchInput: 「戻る」で打っていなければ行き先の語を残し、かけ直さない", () => {
    const old = { value: "/cd/", selectionStart: 4, selectionEnd: 4, selectionDirection: "none", dataset: { q: "/cd/" } };
    const doc = screenWith(old);
    const start = books.captureSearchStart(doc);
    const input = Object.assign(fakeInput("/ab/"), { dataset: { q: "/ab/" } });
    let rendered = 0;
    let scheduled = 0;
    books.renderKeepingSearchInput({
        doc, start, destQ: "/ab/", input,
        render: () => { rendered += 1; doc.current = input; doc.activeElement = null; },
        schedule: () => { scheduled += 1; },
    });
    assert.equal(rendered, 1);
    assert.equal(input.value, "/ab/");
    assert.equal(input.focused, true);
    assert.equal(scheduled, 0);
});

test("renderKeepingSearchInput: 同じ検索の描き直しは送る前の打ちかけを移してかけ直す", () => {
    const old = { value: "abx", selectionStart: 3, selectionEnd: 3, selectionDirection: "none", dataset: { q: "ab" } };
    const doc = screenWith(old);
    const start = books.captureSearchStart(doc);
    const input = Object.assign(fakeInput("ab"), { dataset: { q: "ab" } });
    let scheduled = 0;
    books.renderKeepingSearchInput({
        doc, start, destQ: "ab", input,
        render: () => { doc.current = input; },
        schedule: () => { scheduled += 1; },
    });
    assert.equal(input.value, "abx");
    assert.equal(scheduled, 1);
});

test("showFacetError: 列の文を出す・同じ文が検索欄の下にあれば待ちの印を外すだけ", () => {
    let removed = false;
    const loading = { textContent: "…", remove: () => { removed = true; } };
    books.showFacetError(loading, searchErr("検索に時間がかかりすぎました"), null);
    assert.equal(loading.textContent, "検索に時間がかかりすぎました");
    assert.equal(removed, false);
    books.showFacetError(loading, searchErr("同じ文"), "同じ文");
    assert.equal(removed, true);
});

// --- Fable review: 検索欄は route が画面を解いた時点（スケルトン・per=1 の待ちの前）で控える ---

test("openLibraryRoute: 待ちの前に検索欄を控え、待ちの間に打った文字は描き直しで移す", async () => {
    const old = { value: "a", selectionStart: 1, selectionEnd: 1, selectionDirection: "none", dataset: { q: "" } };
    const doc = screenWith(old);
    let skeleton = 0;
    let passed = null;
    await books.openLibraryRoute("U", { q: "a" }, {
        doc, getHash: () => "#/lib/U?q=a",
        isFreshEntry: () => false,
        showSkeleton: () => { skeleton += 1; },
        // 鍵の確かめ（per=1）の待ちの間に「b」を打つ
        probe: async () => { old.value = "ab"; old.selectionStart = old.selectionEnd = 2; return { ok: true, status: 200 }; },
        onLocked: () => assert.fail("not locked"),
        onUnshared: () => assert.fail("not unshared"),
        renderBooks: (uuid, query, routeHash, searchStart) => { passed = { uuid, routeHash, searchStart }; },
    });
    assert.equal(skeleton, 0);
    assert.deepEqual(passed, { uuid: "U", routeHash: "#/lib/U?q=a", searchStart: { value: "a", q: "" } });
    // 描き直しで、待ちの間に打った「ab」は消えない（かけ直す）
    const input = Object.assign(fakeInput("a"), { dataset: { q: "a" } });
    let scheduled = 0;
    books.renderKeepingSearchInput({
        doc, start: passed.searchStart, destQ: "a", input,
        render: () => { doc.current = input; },
        schedule: () => { scheduled += 1; },
    });
    assert.equal(input.value, "ab");
    assert.equal(scheduled, 1);
});

test("openLibraryRoute: 新しく入るときはスケルトンを出す・施錠の 403 は解錠・404 は配信停止・ほかは投げる", async () => {
    const doc = screenWith(null);
    const base = {
        doc, getHash: () => "#/lib/U", isFreshEntry: () => true,
        renderBooks: () => assert.fail("must not render"),
    };
    let skeleton = 0;
    let locked = 0;
    await books.openLibraryRoute("U", {}, { ...base, showSkeleton: () => { skeleton += 1; },
        probe: async () => ({ ok: false, status: 403, headers: new Headers({ "X-Library-Locked": "1" }) }), onLocked: () => { locked += 1; }, onUnshared: () => {} });
    assert.equal(skeleton, 1);
    assert.equal(locked, 1);
    let unshared = 0;
    await books.openLibraryRoute("U", {}, { ...base, showSkeleton: () => {},
        probe: async () => ({ ok: false, status: 404 }), onLocked: () => {}, onUnshared: () => { unshared += 1; } });
    assert.equal(unshared, 1);
    await assert.rejects(books.openLibraryRoute("U", {}, { ...base, showSkeleton: () => {},
        probe: async () => ({ ok: false, status: 500 }), onLocked: () => {}, onUnshared: () => {} }), /HTTP 500/);
});

// --- 混雑の断り（503 busy）はサーバの文をそのまま出す ---

const BUSY_BODY = { error: { message: "サーバが混み合っています。", code: "busy" } };

test("loadBooksPage: 混雑の断りはサーバの文と code を載せて投げる", async () => {
    stubFetch(503, BUSY_BODY);
    await assert.rejects(books.loadBooksPage("U", PARAMS), (e) =>
        e.status === 503 && e.code === "busy" && e.message === "サーバが混み合っています。");
});

test("openLibraryRoute: 描く前の確かめが混雑で断られても、サーバの文を載せて投げる", async () => {
    await assert.rejects(books.openLibraryRoute("U", {}, {
        doc: screenWith(null), getHash: () => "#/lib/U", isFreshEntry: () => false, showSkeleton: () => {},
        probe: async () => ({ ok: false, status: 503, json: async () => BUSY_BODY }),
        onLocked: () => assert.fail("not locked"), onUnshared: () => assert.fail("not unshared"),
        renderBooks: () => assert.fail("must not render"),
    }), (e) => e.status === 503 && e.code === "busy" && e.message === "サーバが混み合っています。");
});

test("isBusyError: 503 かつ busy だけを混雑とみなす", () => {
    const make = (status, code) => Object.assign(new Error("m"), { status, code });
    assert.equal(api.isBusyError(make(503, "busy")), true);
    assert.equal(api.isBusyError(make(503)), false);
    assert.equal(api.isBusyError(make(400, "busy")), false);
    assert.equal(api.isBusyError(null), false);
});

test("nextPageErrorText: 続きの取得は、混雑ならサーバの文・ほかは今までの文", async () => {
    const { t } = await import("../Sources/LibraryServer/Resources/web/i18n.js");
    const busy = Object.assign(new Error("混雑の文"), { status: 503, code: "busy" });
    assert.equal(books.nextPageErrorText(busy), "混雑の文");
    assert.equal(books.nextPageErrorText(new Error("HTTP 500")), t("読み込みに失敗しました。タップで再試行"));
});
