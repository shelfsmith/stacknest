// SPDX-License-Identifier: MIT
// livesync.js: ライブ同期は短命の鍵だけで張る。交換が取れないときは EventSource を作らず、
// onAuthLost も呼ばず、後で（一定の間隔・タブが見えたとき）もう一度交換を試す。
// 再試行は stopLiveSync・別の書庫への切り替え・片付けで止まる。
// fetch・EventSource・document・localStorage をスタブし、setTimeout は node:test の mock.timers で進める。
import { test, beforeEach, afterEach, mock } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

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
globalThis.location = { hash: "#/lib/U1", search: "", replace: () => {}, reload: () => {} };

const doc = new EventTarget();
doc.visibilityState = "hidden";
globalThis.document = doc;

const sources = [];
class FakeEventSource {
    static CONNECTING = 0;
    static OPEN = 1;
    static CLOSED = 2;
    constructor(url) {
        this.url = url;
        this.readyState = FakeEventSource.CONNECTING;
        this.closed = false;
        this.onopen = null;
        this.onerror = null;
        sources.push(this);
    }
    addEventListener() {}
    close() { this.closed = true; this.readyState = FakeEventSource.CLOSED; }
}
globalThis.EventSource = FakeEventSource;

// 交換の応答を切り替える（null = 失敗の応答）。
let sessionReply = null;
let exchangeCount = 0;
globalThis.fetch = async (url) => {
    if (url === "/api/v1/session") {
        exchangeCount += 1;
        if (!sessionReply) return { ok: false, json: async () => ({}) };
        return { ok: true, json: async () => ({ sessionToken: sessionReply, expiresIn: 1800 }) };
    }
    return { ok: false, json: async () => ({}) };
};

const reset = await import("../Sources/LibraryServer/Resources/web/session-reset.js");
const api = await import("../Sources/LibraryServer/Resources/web/api.js");
const live = await import("../Sources/LibraryServer/Resources/web/livesync.js");
reset.__setClearAllForTesting(async () => {});

/// 交換の fetch → json の待ちが片付くまで進める（setImmediate は mock していない）。
async function flush() {
    for (let i = 0; i < 5; i++) await new Promise((r) => setImmediate(r));
}

function handlers() {
    const calls = { reload: 0, authLost: 0 };
    return {
        calls,
        h: { onReload: () => { calls.reload += 1; }, onAuthLost: () => { calls.authLost += 1; } },
    };
}

function setVisible(v) {
    doc.visibilityState = v ? "visible" : "hidden";
    doc.dispatchEvent(new Event("visibilitychange"));
}

beforeEach(() => {
    mock.timers.enable({ apis: ["setTimeout"] });
    live.stopLiveSync();
    api.invalidateSessionToken();
    localStorage._m.clear();
    localStorage.setItem("stacknest.token", "DEVICE-TOKEN");
    sources.length = 0;
    sessionReply = null;
    exchangeCount = 0;
    doc.visibilityState = "hidden";
});

afterEach(() => {
    live.stopLiveSync();
    mock.timers.reset();
});

test("交換が取れないときは EventSource を作らず、onAuthLost も呼ばない", async () => {
    const { calls, h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    assert.equal(sources.length, 0);
    assert.equal(calls.authLost, 0);
    assert.equal(exchangeCount, 1);
});

test("後の再試行で交換が取れたら、短命の鍵で 1 本だけ張る（間隔）", async () => {
    doc.visibilityState = "visible";
    const { calls, h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    assert.equal(sources.length, 0);

    sessionReply = "SESS-A";
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    await flush();
    assert.equal(sources.length, 1);
    assert.equal(sources[0].url, "/api/v1/events?token=SESS-A");
    assert.ok(!sources[0].url.includes("DEVICE-TOKEN"));
    assert.equal(calls.authLost, 0);

    // 張れた後は、間隔が過ぎても・タブが見えても重ねて張らない。
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS * 3);
    setVisible(true);
    await flush();
    assert.equal(sources.length, 1);
});

test("タブが見えたときは間隔を待たずに再試行する", async () => {
    const { h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    sessionReply = "SESS-B";
    setVisible(true);
    await flush();
    assert.equal(sources.length, 1);
    assert.equal(sources[0].url, "/api/v1/events?token=SESS-B");
});

test("再試行でもまだ取れなければ張らず、また後で試す", async () => {
    doc.visibilityState = "visible";
    const { calls, h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    await flush();
    assert.equal(exchangeCount, 2);
    assert.equal(sources.length, 0);
    assert.equal(calls.authLost, 0);
    sessionReply = "SESS-C";
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    await flush();
    assert.equal(sources.length, 1);
    assert.equal(sources[0].url, "/api/v1/events?token=SESS-C");
});

test("再試行の前に stopLiveSync したら、古い書庫の接続は作らない", async () => {
    const { h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    live.stopLiveSync();
    sessionReply = "SESS-D";
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    setVisible(true);
    await flush();
    assert.equal(sources.length, 0);
    assert.equal(exchangeCount, 1);
});

test("再試行の前に別の書庫へ移ったら、古い書庫の再試行は張らない", async () => {
    const a = handlers();
    await live.startLiveSync("U1", a.h);
    await flush();
    sessionReply = "SESS-E";
    const b = handlers();
    await live.startLiveSync("U2", b.h);
    await flush();
    assert.equal(sources.length, 1, "新しい書庫の 1 本だけ");
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    setVisible(true);
    await flush();
    assert.equal(sources.length, 1);
});

test("片付け（resetSession）の後は、再試行の時が来ても張らない", async () => {
    const { h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    await reset.resetSession({ reload: false });
    sessionReply = "SESS-F";
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    setVisible(true);
    await flush();
    assert.equal(sources.length, 0);
    assert.equal(exchangeCount, 1);
});

test("交換の途中で stopLiveSync → 同じ書庫で張り直しても、接続は 1 本", async () => {
    sessionReply = "SESS-G";
    const { h } = handlers();
    const first = live.startLiveSync("U1", h);
    live.stopLiveSync();
    const second = live.startLiveSync("U1", h);
    await Promise.all([first, second]);
    await flush();
    assert.equal(sources.length, 1);
});

test("張った接続が閉じた後の張り直しも短命の鍵だけを使う（取れなければ張らない）", async () => {
    doc.visibilityState = "visible";
    sessionReply = "SESS-H";
    const { calls, h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    assert.equal(sources.length, 1);

    // 共有サーバが再起動して短命の鍵が無効になり、接続が閉じる。onAuthLost は 1 回（route() へ）。
    sessionReply = null;
    sources[0].readyState = FakeEventSource.CLOSED;
    sources[0].onerror();
    assert.equal(calls.authLost, 1);

    // route() の再描画が startLiveSync を呼ぶ。交換が取れなければ永続の鍵には戻らず張らない。
    await live.startLiveSync("U1", h);
    await flush();
    assert.equal(sources.length, 1);
    assert.equal(calls.authLost, 1);

    sessionReply = "SESS-I";
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    await flush();
    assert.equal(sources.length, 2);
    assert.equal(sources[1].url, "/api/v1/events?token=SESS-I");
});

// 回帰: 発行数の上限で古いセッションの鍵が効かなくなり（購読が 401 で閉じる）、
// 次の startLiveSync では古い鍵を使い回さず、交換し直した新しい鍵ですぐに張り直す。
test("セッションの鍵が効かなくなって閉じたら、交換し直した新しい鍵ですぐに張り直す", async () => {
    sessionReply = "SESS-OLD";
    const { calls, h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    assert.equal(sources.length, 1);
    assert.equal(sources[0].url, "/api/v1/events?token=SESS-OLD");
    assert.equal(exchangeCount, 1);

    sessionReply = "SESS-NEW";
    sources[0].readyState = FakeEventSource.CLOSED;
    sources[0].onerror();
    assert.equal(calls.authLost, 1);
    assert.ok(sources[0].closed);

    await live.startLiveSync("U1", h);
    await flush();
    assert.equal(exchangeCount, 2);
    assert.equal(sources.length, 2);
    assert.equal(sources[1].url, "/api/v1/events?token=SESS-NEW");
});

test("livesync.js は永続の鍵を読まない", () => {
    const src = readFileSync(new URL("../Sources/LibraryServer/Resources/web/livesync.js", import.meta.url), "utf8");
    assert.ok(!src.includes("deviceToken"));
});

test("再試行で張った接続は、開いたときに取りこぼしを 1 回読み直す", async () => {
    doc.visibilityState = "visible";
    const { calls, h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    sessionReply = "SESS-J";
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS);
    await flush();
    assert.equal(sources.length, 1);
    sources[0].onopen();
    mock.timers.tick(500);
    assert.equal(calls.reload, 1);
});

test("最初の描画で張った接続は、開いたときに読み直さない（今のまま）", async () => {
    sessionReply = "SESS-K";
    const { calls, h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    sources[0].onopen();
    mock.timers.tick(500);
    assert.equal(calls.reload, 0);
});

test("タブが隠れている間は間隔のタイマーを置かず、見えたときに 1 回だけ試す", async () => {
    const { h } = handlers();
    await live.startLiveSync("U1", h);
    await flush();
    assert.equal(exchangeCount, 1);
    mock.timers.tick(live.LIVE_SYNC_RETRY_MS * 10);
    await flush();
    assert.equal(exchangeCount, 1, "隠れている間は交換しない");
    sessionReply = "SESS-L";
    setVisible(true);
    await flush();
    assert.equal(exchangeCount, 2);
    assert.equal(sources.length, 1);
    assert.equal(sources[0].url, "/api/v1/events?token=SESS-L");
});
