// SPDX-License-Identifier: MIT
// pairing.js: ペアリングの鍵を確かめてから保存する処理（確かめ・判定・URL からの取り出し・入口・
// 確かめの間の route() の止め方）を確かめる。localStorage・sessionStorage・location をスタブし、
// IndexedDB の消去は差し替えて数える。
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- ブラウザ API のスタブ（import より前に用意する） ----------------------
function makeStorage() {
    const m = new Map();
    return {
        _m: m,
        get length() { return m.size; },
        key: (i) => [...m.keys()][i] ?? null,
        getItem: (k) => (m.has(k) ? m.get(k) : null),
        setItem: (k, v) => m.set(k, String(v)),
        removeItem: (k) => m.delete(k),
    };
}
globalThis.localStorage = makeStorage();
globalThis.sessionStorage = makeStorage();
const locCalls = { replace: [], reload: 0 };
globalThis.location = {
    hash: "#/libraries",
    search: "",
    replace: (h) => { locCalls.replace.push(h); },
    reload: () => { locCalls.reload += 1; },
};

const reset = await import("../Sources/LibraryServer/Resources/web/session-reset.js");
const i18n = await import("../Sources/LibraryServer/Resources/web/i18n.js");
const pairing = await import("../Sources/LibraryServer/Resources/web/pairing.js");

i18n.__setLangForTesting("ja");
let clearAllCount = 0;
reset.__setClearAllForTesting(async () => { clearAllCount += 1; });

const TOKEN_KEY = "stacknest.token";

beforeEach(() => {
    localStorage._m.clear();
    sessionStorage._m.clear();
    locCalls.replace = [];
    locCalls.reload = 0;
    clearAllCount = 0;
});

function response(status, body) {
    return {
        status,
        ok: status >= 200 && status < 300,
        json: async () => {
            if (body === undefined) throw new SyntaxError("no body");
            return body;
        },
    };
}

/// 決まった応答を順に返す fetch。呼び出しを記録する。
function fetchSeq(...replies) {
    const calls = [];
    const impl = async (url, options) => {
        calls.push({ url, options });
        const r = replies.length > 1 ? replies.shift() : replies[0];
        if (r instanceof Error) throw r;
        return r;
    };
    impl.calls = calls;
    return impl;
}

/// 試験用の ui。呼び出しを記録し、確かめ・もう一度の答えを差し込める。
function makeUI({ confirm = true, retry = [] } = {}) {
    const log = { checking: 0, confirm: [], retry: 0, retryTexts: [], toasts: [] };
    return {
        log,
        showChecking() { log.checking += 1; },
        async showConfirm(tier) { log.confirm.push(tier); return confirm; },
        async showRetry(message) { log.retry += 1; log.retryTexts.push(message); return retry.length ? retry.shift() : undefined; },
        toast(msg) { log.toasts.push(msg); },
    };
}

function deferred() {
    let resolve;
    const promise = new Promise((r) => { resolve = r; });
    return { promise, resolve };
}

/// resetSession を包んで呼び出しの引数を記録する。
function spyReset() {
    const calls = [];
    const impl = (opts) => { calls.push(opts); return reset.resetSession(opts); };
    impl.calls = calls;
    return impl;
}

// ---- checkPairingToken ------------------------------------------------------

test("checkPairingToken: 200 with a known tier is valid", async () => {
    const f = fetchSeq(response(200, { tier: "edit", role: "write" }));
    assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: f }), { status: "valid", tier: "edit" });
});

test("checkPairingToken: 200 without a tier is unreachable", async () => {
    const f = fetchSeq(response(200, {}));
    assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: f }), { status: "unreachable" });
    const g = fetchSeq(response(200, { tier: "owner" }));
    assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: g }), { status: "unreachable" });
    const h = fetchSeq(response(200, undefined));
    assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: h }), { status: "unreachable" });
});

test("checkPairingToken: 401 is rejected and 403 is refused", async () => {
    for (const [s, status] of [[401, "rejected"], [403, "refused"]]) {
        const f = fetchSeq(response(s, {}));
        assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: f }), { status }, `status ${s}`);
    }
});

test("checkPairingToken: 429 and 500 are unreachable", async () => {
    for (const s of [429, 500]) {
        const f = fetchSeq(response(s, { tier: "admin" }));
        assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: f }), { status: "unreachable" }, `status ${s}`);
    }
});

test("checkPairingToken: a throwing fetch is unreachable", async () => {
    const f = fetchSeq(new TypeError("Failed to fetch"));
    assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: f }), { status: "unreachable" });
});

test("checkPairingToken: a fetch that never returns times out as unreachable", async () => {
    const f = () => new Promise(() => {});
    const started = Date.now();
    assert.deepEqual(await pairing.checkPairingToken("T", { fetchImpl: f, timeoutMs: 10 }), { status: "unreachable" });
    assert.ok(Date.now() - started < 2000);
});

test("checkPairingToken: sends the candidate token, not the stored one", async () => {
    localStorage.setItem(TOKEN_KEY, "STORED");
    const f = fetchSeq(response(200, { tier: "read" }));
    await pairing.checkPairingToken("CANDIDATE", { fetchImpl: f });
    assert.equal(f.calls.length, 1);
    assert.equal(f.calls[0].url, "/api/v1/me");
    assert.equal(f.calls[0].options.headers.Authorization, "Bearer CANDIDATE");
    assert.equal(localStorage.getItem(TOKEN_KEY), "STORED");
});

// ---- decidePairing ----------------------------------------------------------

test("decidePairing: the outcomes", () => {
    const valid = { status: "valid", tier: "read" };
    assert.equal(pairing.decidePairing(null, "B", valid), "save");
    assert.equal(pairing.decidePairing("B", "B", valid), "save");
    assert.equal(pairing.decidePairing("A", "B", valid), "confirm");
    assert.equal(pairing.decidePairing("A", "B", { status: "rejected" }), "reject");
    assert.equal(pairing.decidePairing(null, "B", { status: "rejected" }), "reject");
    assert.equal(pairing.decidePairing("A", "B", { status: "refused" }), "refused");
    assert.equal(pairing.decidePairing(null, "B", { status: "refused" }), "refused");
    assert.equal(pairing.decidePairing(null, "B", { status: "unreachable" }), "retry");
    assert.equal(pairing.decidePairing("A", "B", { status: "unreachable" }), "retry");
});

// ---- extractPairingToken ----------------------------------------------------

test("extractPairingToken: reads and decodes the token from the hash", () => {
    assert.equal(pairing.extractPairingToken("#token=abc"), "abc");
    assert.equal(pairing.extractPairingToken("#/libraries&token=a%2Bb"), "a+b");
    assert.equal(pairing.extractPairingToken("#token="), null);
    assert.equal(pairing.extractPairingToken("#token=%E0"), null);
    assert.equal(pairing.extractPairingToken("#/libraries"), null);
    assert.equal(pairing.extractPairingToken(""), null);
});

test("hasPairingToken: sees the parameter even when it cannot be read", () => {
    assert.equal(pairing.hasPairingToken("#token="), true);
    assert.equal(pairing.hasPairingToken("#token=%E0"), true);
    assert.equal(pairing.hasPairingToken("#/libraries&token=x"), true);
    assert.equal(pairing.hasPairingToken("#/libraries"), false);
    assert.equal(pairing.hasPairingToken("#/lib/abc?q=token"), false);
});

// ---- acceptPairingToken -----------------------------------------------------

test("firstPairingSaves: no stored token and a valid candidate are saved", async () => {
    const ui = makeUI();
    const r = spyReset();
    const result = await pairing.acceptPairingToken("NEW", ui,
        { fetchImpl: fetchSeq(response(200, { tier: "read" })), reset: r });
    assert.equal(result, "saved");
    assert.equal(localStorage.getItem(TOKEN_KEY), "NEW");
    assert.deepEqual(locCalls.replace, ["#/libraries"]);
    assert.equal(ui.log.checking, 1);
    assert.equal(ui.log.confirm.length, 0);
    assert.equal(r.calls.length, 0);
});

test("samePairingLinkDoesNothing: the same token skips confirmation and reset", async () => {
    localStorage.setItem(TOKEN_KEY, "T");
    const ui = makeUI();
    const r = spyReset();
    await pairing.acceptPairingToken("T", ui,
        { fetchImpl: fetchSeq(response(200, { tier: "edit" })), reset: r });
    assert.equal(ui.log.confirm.length, 0);
    assert.equal(r.calls.length, 0);
    assert.equal(clearAllCount, 0);
    assert.equal(locCalls.reload, 0);
    assert.equal(localStorage.getItem(TOKEN_KEY), "T");
});

test("differentTokenCancelled: declining keeps the stored token", async () => {
    localStorage.setItem(TOKEN_KEY, "A");
    sessionStorage.setItem("stacknest.libtoken.X", "LX");
    const ui = makeUI({ confirm: false });
    const r = spyReset();
    const result = await pairing.acceptPairingToken("B", ui,
        { fetchImpl: fetchSeq(response(200, { tier: "admin" })), reset: r });
    assert.equal(result, "cancelled");
    assert.deepEqual(ui.log.confirm, ["admin"]);
    assert.equal(r.calls.length, 0);
    assert.equal(localStorage.getItem(TOKEN_KEY), "A");
    assert.equal(sessionStorage.getItem("stacknest.libtoken.X"), "LX");
    assert.deepEqual(locCalls.replace, ["#/libraries"]);
    assert.equal(locCalls.reload, 0);
});

test("differentTokenSwitched: accepting resets, saves the new token and reloads once", async () => {
    localStorage.setItem(TOKEN_KEY, "A");
    sessionStorage.setItem("stacknest.libtoken.X", "LX");
    const ui = makeUI({ confirm: true });
    const r = spyReset();
    const result = await pairing.acceptPairingToken("B", ui,
        { fetchImpl: fetchSeq(response(200, { tier: "edit" })), reset: r });
    assert.equal(result, "switched");
    assert.equal(r.calls.length, 1);
    assert.equal(r.calls[0].reload, false);
    assert.equal(r.calls[0].navigate, "#/libraries");
    assert.equal(r.calls[0].keepDeviceToken, true);
    assert.equal(localStorage.getItem(TOKEN_KEY), "B");
    assert.equal(sessionStorage.getItem("stacknest.libtoken.X"), null);
    assert.equal(clearAllCount, 1);
    assert.equal(locCalls.replace.at(-1), "#/libraries");
    assert.equal(locCalls.reload, 1, "読み直しは 1 回だけ");
});

test("switchWritesDeviceTokenOnce: other tabs see a single change from A to B", async () => {
    localStorage.setItem(TOKEN_KEY, "A");
    const writes = [];
    const origSet = localStorage.setItem, origRemove = localStorage.removeItem;
    localStorage.setItem = (k, v) => { if (k === TOKEN_KEY) writes.push(["set", v]); origSet(k, v); };
    localStorage.removeItem = (k) => { if (k === TOKEN_KEY) writes.push(["remove"]); origRemove(k); };
    try {
        await pairing.acceptPairingToken("B", makeUI({ confirm: true }),
            { fetchImpl: fetchSeq(response(200, { tier: "edit" })), reset: spyReset() });
    } finally {
        localStorage.setItem = origSet;
        localStorage.removeItem = origRemove;
    }
    assert.deepEqual(writes, [["set", "B"]]);
});

let holdResetHook = null;
reset.registerResetHook(() => holdResetHook?.promise);

test("switchDuringOverlappingReset: ends on the library list", async () => {
    localStorage.setItem(TOKEN_KEY, "A");
    holdResetHook = deferred();
    // Another reset (e.g. after a 401) is already running and navigates to the pairing screen.
    const other = reset.resetSession({ reload: false });
    const switching = pairing.acceptPairingToken("B", makeUI({ confirm: true }),
        { fetchImpl: fetchSeq(response(200, { tier: "edit" })), reset: spyReset() });
    await new Promise((r) => setTimeout(r, 20));
    holdResetHook.resolve();
    holdResetHook = null;
    await Promise.all([other, switching]);
    assert.equal(localStorage.getItem(TOKEN_KEY), "B");
    assert.equal(locCalls.replace.at(-1), "#/libraries");
    assert.equal(locCalls.reload, 1);
});

test("rejectedKeepsExisting: a rejected candidate is not saved", async () => {
    localStorage.setItem(TOKEN_KEY, "A");
    const ui = makeUI();
    const r = spyReset();
    const result = await pairing.acceptPairingToken("B", ui,
        { fetchImpl: fetchSeq(response(401, {})), reset: r });
    assert.equal(result, "rejected");
    assert.equal(localStorage.getItem(TOKEN_KEY), "A");
    assert.deepEqual(ui.log.toasts, ["このペアリングのリンクは使えません"]);
    assert.equal(r.calls.length, 0);
    assert.equal(clearAllCount, 0);
    assert.equal(locCalls.reload, 0);
});

test("rejectedManualEntry: a typed token uses the token wording", async () => {
    const ui = makeUI();
    const result = await pairing.acceptPairingToken("B", ui,
        { fetchImpl: fetchSeq(response(401, {})), reset: spyReset(), source: "manual" });
    assert.equal(result, "rejected");
    assert.deepEqual(ui.log.toasts, ["トークンが正しくありません"]);
    assert.equal(localStorage.getItem(TOKEN_KEY), null);
});

test("unreachableWithStoredTokenKeepsIt: no retry prompt, a toast instead", async () => {
    localStorage.setItem(TOKEN_KEY, "A");
    const ui = makeUI();
    const result = await pairing.acceptPairingToken("B", ui,
        { fetchImpl: fetchSeq(response(500, {})), reset: spyReset() });
    assert.equal(result, "unreachable");
    assert.equal(ui.log.retry, 0);
    assert.deepEqual(ui.log.toasts, ["サーバに接続できません"]);
    assert.equal(localStorage.getItem(TOKEN_KEY), "A");
});

test("refusedWithStoredTokenKeepsIt: the refusal is shown and nothing is saved", async () => {
    localStorage.setItem(TOKEN_KEY, "A");
    const ui = makeUI();
    const result = await pairing.acceptPairingToken("B", ui,
        { fetchImpl: fetchSeq(response(403, {})), reset: spyReset() });
    assert.equal(result, "refused");
    assert.equal(ui.log.retry, 0);
    assert.deepEqual(ui.log.toasts, ["サーバに断られました"]);
    assert.equal(localStorage.getItem(TOKEN_KEY), "A");
});

test("firstPairingRefused: offers a retry with the reason, and can be given up", async () => {
    const ui = makeUI({ retry: [undefined, undefined, false] });
    const f = fetchSeq(response(403, {}), response(500, {}), response(403, {}));
    const result = await pairing.acceptPairingToken("NEW", ui, { fetchImpl: f, reset: spyReset() });
    assert.equal(result, "abandoned");
    assert.equal(f.calls.length, 3);
    assert.deepEqual(ui.log.retryTexts, ["サーバに断られました", "サーバに接続できません", "サーバに断られました"]);
    assert.deepEqual(ui.log.toasts, []);
    assert.equal(localStorage.getItem(TOKEN_KEY), null);
});

test("firstPairingRetry: retries with the same candidate after the prompt", async () => {
    const ui = makeUI();
    const f = fetchSeq(new TypeError("offline"), response(200, { tier: "read" }));
    const result = await pairing.acceptPairingToken("NEW", ui, { fetchImpl: f, reset: spyReset() });
    assert.equal(result, "saved");
    assert.equal(ui.log.retry, 1);
    assert.equal(ui.log.checking, 2);
    assert.equal(f.calls.length, 2);
    assert.equal(f.calls[1].options.headers.Authorization, "Bearer NEW");
    assert.equal(localStorage.getItem(TOKEN_KEY), "NEW");
});

test("firstPairingRetry: repeats while the prompt is answered", async () => {
    const ui = makeUI();
    const f = fetchSeq(response(500, {}), response(503, {}), response(200, { tier: "admin" }));
    const result = await pairing.acceptPairingToken("NEW", ui, { fetchImpl: f, reset: spyReset() });
    assert.equal(result, "saved");
    assert.equal(ui.log.retry, 2);
    assert.equal(localStorage.getItem(TOKEN_KEY), "NEW");
});

test("firstPairingAbandoned: leaving the retry prompt saves nothing", async () => {
    const ui = makeUI({ retry: [false] });
    const f = fetchSeq(response(500, {}));
    const result = await pairing.acceptPairingToken("NEW", ui, { fetchImpl: f, reset: spyReset() });
    assert.equal(result, "abandoned");
    assert.equal(f.calls.length, 1);
    assert.equal(localStorage.getItem(TOKEN_KEY), null);
    assert.deepEqual(locCalls.replace, []);
});

test("tierLabel: display names for the three tiers", () => {
    assert.equal(pairing.tierLabel("read"), "読むだけ");
    assert.equal(pairing.tierLabel("edit"), "編集");
    assert.equal(pairing.tierLabel("admin"), "管理");
});

// ---- createPairingGate ------------------------------------------------------

test("gate: route does not run while a check is pending, and runs once after", async () => {
    let routes = 0;
    const gate = pairing.createPairingGate(() => { routes += 1; });
    const d = deferred();
    const held = gate.hold(() => d.promise);
    assert.equal(gate.pending, true);
    gate.route();
    gate.route();
    assert.equal(routes, 0);
    d.resolve("saved");
    await held;
    assert.equal(gate.pending, false);
    assert.equal(routes, 1);
    gate.route();
    assert.equal(routes, 2);
});

test("gate: routeAfter routes once even if nothing was deferred", async () => {
    let routes = 0;
    const gate = pairing.createPairingGate(() => { routes += 1; });
    await gate.hold(async () => "rejected", { routeAfter: true });
    assert.equal(routes, 1);
});

test("gate: without routeAfter and with nothing deferred, it does not route", async () => {
    let routes = 0;
    const gate = pairing.createPairingGate(() => { routes += 1; });
    await gate.hold(async () => "saved");
    assert.equal(routes, 0);
});

test("gate: after a switch, route stays stopped until the reload", async () => {
    let routes = 0;
    const gate = pairing.createPairingGate(() => { routes += 1; });
    await gate.hold(async () => "switched", { routeAfter: true });
    gate.route();
    assert.equal(routes, 0);
});

test("gate: a second hold while pending is ignored", async () => {
    const gate = pairing.createPairingGate(() => {});
    const d = deferred();
    const first = gate.hold(() => d.promise);
    let ran = false;
    const second = await gate.hold(async () => { ran = true; return "saved"; });
    assert.equal(second, null);
    assert.equal(ran, false);
    d.resolve("saved");
    await first;
});

test("gate: an exception in the check still releases route", async () => {
    let routes = 0;
    const gate = pairing.createPairingGate(() => { routes += 1; });
    await assert.rejects(gate.hold(async () => { throw new Error("x"); }, { routeAfter: true }));
    assert.equal(gate.pending, false);
    assert.equal(routes, 1);
});
