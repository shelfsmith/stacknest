// SPDX-License-Identifier: MIT
// G76 (smoke 4-3): 検索欄で日本語を IME で変換している途中に、ライブ同期の通知で画面が描き直されて
// 変換が途切れる（確定扱い・キャレットが先頭へ・未確定の文字で検索）不具合の直し。
// 「今の画面の検索欄が変換中なら描き直しを保留する」判断と、変換が終わった後に保留を解く判断を確かめる。
import { test } from "node:test";
import assert from "node:assert/strict";

globalThis.localStorage = { getItem: () => "TOKEN", setItem: () => {}, removeItem: () => {} };
globalThis.sessionStorage = { getItem: () => null, setItem: () => {}, removeItem: () => {} };

const books = await import("../Sources/LibraryServer/Resources/web/books.js");

const composingInput = () => ({ value: "にほん", dataset: { composing: "1" } });

test("liveReloadAction: フォーカス中の検索欄が変換中なら描き直しを保留する", () => {
    const input = composingInput();
    assert.equal(books.liveReloadAction({ activeElement: input }, () => input), "defer");
});

test("liveReloadAction: 変換中でなければ今までどおりすぐ描き直す", () => {
    const input = { value: "abc", dataset: {} };
    assert.equal(books.liveReloadAction({ activeElement: input }, () => input), "reload");
});

test("liveReloadAction: 検索欄にフォーカスが無ければ（変換中の印が残っていても）すぐ描き直す", () => {
    const input = composingInput();
    assert.equal(books.liveReloadAction({ activeElement: {} }, () => input), "reload");
});

test("liveReloadAction: 今の画面に検索欄が無ければ（別の画面・欄が消えた）すぐ描き直す", () => {
    assert.equal(books.liveReloadAction({ activeElement: null }, () => null), "reload");
});


test("settledSearchAction: 変換中ならまだ何もしない（未確定の文字で検索しない）", () => {
    assert.equal(books.settledSearchAction({ composing: true, value: "にほn", q: "", reloadPending: true }), "wait");
    assert.equal(books.settledSearchAction({ composing: true, value: "にほn", q: "", reloadPending: false }), "wait");
});

test("settledSearchAction: 確定した文字が今の検索と違えば検索する（描き直しを兼ねるので保留の分は描かない）", () => {
    assert.equal(books.settledSearchAction({ composing: false, value: "日本", q: "", reloadPending: true }), "search");
    assert.equal(books.settledSearchAction({ composing: false, value: "日本", q: "", reloadPending: false }), "search");
});

test("settledSearchAction: 文字が今の検索と同じで保留があれば 1 回だけ描き直す", () => {
    assert.equal(books.settledSearchAction({ composing: false, value: "日本", q: "日本", reloadPending: true }), "reload");
});

test("settledSearchAction: 文字が同じで保留も無ければ何もしない（今のまま）", () => {
    assert.equal(books.settledSearchAction({ composing: false, value: "日本", q: "日本", reloadPending: false }), "none");
});

const docWith = (input, active = input) => ({ activeElement: active, querySelector: () => input });

test("holdRedrawWhileComposing: 変換中なら今の欄に保留の印を付けて true（描き直さない）", () => {
    const input = composingInput();
    assert.equal(books.holdRedrawWhileComposing(docWith(input)), true);
    assert.equal(input.dataset.reloadPending, "1");
});

test("holdRedrawWhileComposing: 変換中でない・フォーカスが無い・欄が無いなら false で印を付けない", () => {
    const idle = { value: "abc", dataset: {} };
    assert.equal(books.holdRedrawWhileComposing(docWith(idle)), false);
    assert.equal(idle.dataset.reloadPending, undefined);
    const unfocused = composingInput();
    assert.equal(books.holdRedrawWhileComposing(docWith(unfocused, {})), false);
    assert.equal(unfocused.dataset.reloadPending, undefined);
    assert.equal(books.holdRedrawWhileComposing(docWith(null, null)), false);
});

test("holdRedrawWhileComposing: 古い欄に印が残っていても、今の欄に印が無ければ止めず、どちらにも保留を付けない", () => {
    const oldInput = composingInput();
    const newInput = { value: "にほん", dataset: {} };
    // 古い欄は DOM から外れ、querySelector が返すのは作り直した新しい欄。
    assert.equal(books.holdRedrawWhileComposing(docWith(newInput)), false);
    assert.equal(newInput.dataset.reloadPending, undefined);
    assert.equal(oldInput.dataset.reloadPending, undefined);
});

// --- makeReloadHandler（ライブ同期の onReload） ---

test("makeReloadHandler: 変換中は route を呼ばず、今の欄に保留の印を付ける", () => {
    const input = composingInput();
    let routes = 0;
    books.makeReloadHandler(docWith(input), () => { routes++; })();
    assert.equal(routes, 0);
    assert.equal(input.dataset.reloadPending, "1");
});

test("makeReloadHandler: 変換中でなければ route を 1 回呼ぶ（今のまま）", () => {
    const input = { value: "abc", dataset: {} };
    let routes = 0;
    books.makeReloadHandler(docWith(input), () => { routes++; })();
    assert.equal(routes, 1);
    assert.equal(input.dataset.reloadPending, undefined);
    let routes2 = 0;
    books.makeReloadHandler(docWith(null, null), () => { routes2++; })();
    assert.equal(routes2, 1);
});

// --- runSettledSearch（検索欄のデバウンスが切れたとき） ---

function settledEnv({ value, q, dataset = {}, isConnected = true, hashMoves = true }) {
    let hash = "#/lib/U?q=old";
    const calls = { navigate: [], route: 0 };
    const search = { value, dataset, isConnected };
    const env = {
        search, q,
        getHash: () => hash,
        navigate: (v) => { calls.navigate.push(v); if (hashMoves) hash = `#/lib/U?q=${v}`; },
        route: () => { calls.route++; },
    };
    return { env, calls, search };
}

test("runSettledSearch: 文字が変わって hash も変われば navigate だけ（保留があっても route しない）", () => {
    const { env, calls } = settledEnv({ value: "日本", q: "", dataset: { reloadPending: "1" } });
    assert.equal(books.runSettledSearch(env), "search");
    assert.deepEqual(calls.navigate, ["日本"]);
    assert.equal(calls.route, 0);
});

test("runSettledSearch: navigate しても hash が同じで保留があれば、印を消して route を 1 回", () => {
    const { env, calls, search } = settledEnv({
        value: "日本", q: "", dataset: { reloadPending: "1" }, hashMoves: false });
    assert.equal(books.runSettledSearch(env), "search");
    assert.deepEqual(calls.navigate, ["日本"]);
    assert.equal(calls.route, 1);
    assert.equal(search.dataset.reloadPending, undefined);
});

test("runSettledSearch: hash が同じでも保留が無ければ route しない", () => {
    const { env, calls } = settledEnv({ value: "日本", q: "", hashMoves: false });
    books.runSettledSearch(env);
    assert.equal(calls.route, 0);
});

test("runSettledSearch: 欄が外れていても検索は送る（打った検索を落とさない）", () => {
    const { env, calls } = settledEnv({ value: "日本", q: "", isConnected: false });
    assert.equal(books.runSettledSearch(env), "search");
    assert.deepEqual(calls.navigate, ["日本"]);
});

test("runSettledSearch: 文字が同じで保留があれば印を消して route を 1 回", () => {
    const { env, calls, search } = settledEnv({ value: "日本", q: "日本", dataset: { reloadPending: "1" } });
    assert.equal(books.runSettledSearch(env), "reload");
    assert.equal(calls.route, 1);
    assert.equal(calls.navigate.length, 0);
    assert.equal(search.dataset.reloadPending, undefined);
});

test("runSettledSearch: reload でも欄が外れていたら何も呼ばない", () => {
    const { env, calls } = settledEnv({
        value: "日本", q: "日本", dataset: { reloadPending: "1" }, isConnected: false });
    books.runSettledSearch(env);
    assert.equal(calls.route, 0);
    assert.equal(calls.navigate.length, 0);
});

test("runSettledSearch: wait（変換中）と none（何も変わらない）では何も呼ばない", () => {
    const w = settledEnv({ value: "にほn", q: "", dataset: { composing: "1", reloadPending: "1" } });
    assert.equal(books.runSettledSearch(w.env), "wait");
    assert.equal(w.calls.route, 0);
    assert.equal(w.calls.navigate.length, 0);
    const n = settledEnv({ value: "日本", q: "日本" });
    assert.equal(books.runSettledSearch(n.env), "none");
    assert.equal(n.calls.route, 0);
    assert.equal(n.calls.navigate.length, 0);
});

// --- attachSearchComposition（検索欄の composition／input／blur） ---

function fakeSearch() {
    const t = new EventTarget();
    t.dataset = {};
    t.value = "";
    return t;
}
const ev = (type, props = {}) => Object.assign(new Event(type), props);

test("attachSearchComposition: input(isComposing) → compositionend の順で、確定後に 1 回だけ検索を組む", () => {
    const s = fakeSearch();
    let scheduled = 0;
    books.attachSearchComposition(s, () => { scheduled++; });
    s.dispatchEvent(ev("compositionstart"));
    s.dispatchEvent(ev("input", { isComposing: true }));
    assert.equal(s.dataset.composing, "1");
    assert.equal(scheduled, 0);
    s.dispatchEvent(ev("compositionend"));
    assert.equal(s.dataset.composing, undefined);
    assert.equal(scheduled, 1);
});

test("attachSearchComposition: compositionend → input(isComposing=false) の順でも印は外れ、検索を組む", () => {
    const s = fakeSearch();
    let scheduled = 0;
    books.attachSearchComposition(s, () => { scheduled++; });
    s.dispatchEvent(ev("compositionstart"));
    s.dispatchEvent(ev("compositionend"));
    s.dispatchEvent(ev("input", { isComposing: false }));
    assert.equal(s.dataset.composing, undefined);
    assert.ok(scheduled >= 1);
});

test("attachSearchComposition: 印が残ったまま isComposing=false の input が来たら印を外して検索を組む（保険）", () => {
    const s = fakeSearch();
    let scheduled = 0;
    books.attachSearchComposition(s, () => { scheduled++; });
    s.dispatchEvent(ev("compositionstart")); // compositionend が来ないまま
    s.dispatchEvent(ev("input", { isComposing: false }));
    assert.equal(s.dataset.composing, undefined);
    assert.equal(scheduled, 1);
});

test("attachSearchComposition: compositionstart が来なくても isComposing の input で印を付ける", () => {
    const s = fakeSearch();
    let scheduled = 0;
    books.attachSearchComposition(s, () => { scheduled++; });
    s.dispatchEvent(ev("input", { isComposing: true }));
    assert.equal(s.dataset.composing, "1");
    assert.equal(scheduled, 0);
});

test("attachSearchComposition: 変換中でない普通の input はそのまま検索を組む（今のまま）", () => {
    const s = fakeSearch();
    let scheduled = 0;
    books.attachSearchComposition(s, () => { scheduled++; });
    s.dispatchEvent(ev("input"));
    assert.equal(scheduled, 1);
});

test("attachSearchComposition: 変換中・保留ありで blur したら印を外して検索を組む。何も無い blur は何もしない", () => {
    const s = fakeSearch();
    let scheduled = 0;
    books.attachSearchComposition(s, () => { scheduled++; });
    s.dispatchEvent(ev("blur"));
    assert.equal(scheduled, 0);
    s.dispatchEvent(ev("compositionstart"));
    s.dataset.reloadPending = "1";
    s.dispatchEvent(ev("blur"));
    assert.equal(s.dataset.composing, undefined);
    assert.equal(scheduled, 1);
});

test("attachSearchComposition: isComposing を持たないブラウザ（undefined）では、印があれば input を無視する", () => {
    const s = fakeSearch();
    let scheduled = 0;
    books.attachSearchComposition(s, () => { scheduled++; });
    s.dispatchEvent(ev("compositionstart"));
    s.dispatchEvent(ev("input")); // isComposing が無い（古い Safari）
    assert.equal(s.dataset.composing, "1");
    assert.equal(scheduled, 0);
});
