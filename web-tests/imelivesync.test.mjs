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

test("liveReloadAction: 作り直した欄は前の欄の変換中の印を引き継がない", () => {
    const oldInput = composingInput();
    const newInput = { value: "にほん", dataset: {} };
    // 古い欄は DOM から外れ、今の画面の欄（find が返すもの）は新しい欄。
    assert.equal(books.liveReloadAction({ activeElement: newInput }, () => newInput), "reload");
    assert.equal(oldInput.dataset.composing, "1");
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
