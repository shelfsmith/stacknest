// SPDX-License-Identifier: MIT
// Web クライアントの書き込み（GET 以外）は、既定のモードの fetch だけで送る。
// サーバは `Referrer-Policy: no-referrer` を付け、共有の口の書き込みは `Origin` のホストとポートを
// `Host` と比べる（`Origin: null` は断る）。既定のモードの fetch はページの本当の Origin を送るので通る。
// `mode` の指定・`keepalive`・`sendBeacon`・フォームの POST・XHR に変えると Origin の扱いが変わりうるため、
// ここで形を固定する（ソースの走査と、fetch を差し替えた呼び出しの両方）。
import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const webDir = join(dirname(fileURLToPath(import.meta.url)), "..", "Sources", "LibraryServer", "Resources", "web");
// vendor/ は readdirSync の直下だけを見るので入らない（ディレクトリは拡張子で落ちる）。
const sources = readdirSync(webDir)
    .filter((f) => f.endsWith(".js") || f.endsWith(".html"))
    .map((f) => ({ name: f, code: stripComments(readFileSync(join(webDir, f), "utf8")) }));

/// コメントを除く（行頭の `//`・空白の後の `// `・`/* */`・`<!-- -->`）。文字列中の `http://` は残す。
function stripComments(src) {
    return src
        .replace(/\/\*[\s\S]*?\*\//g, "")
        .replace(/<!--[\s\S]*?-->/g, "")
        .replace(/^\s*\/\/.*$/gm, "")
        .replace(/\s\/\/\s.*$/gm, "");
}

function offenders(pattern) {
    return sources.filter((s) => pattern.test(s.code)).map((s) => s.name);
}

test("Web のスクリプト・HTML が見つかる", () => {
    assert.ok(sources.some((s) => s.name === "api.js"));
    assert.ok(sources.some((s) => s.name === "index.html"));
});

test("fetch の options に mode を指定しない", () => {
    assert.deepEqual(offenders(/\bmode\s*:/), []);
});

test("keepalive・sendBeacon・XMLHttpRequest・new Request を使わない", () => {
    assert.deepEqual(offenders(/\bkeepalive\b/), []);
    assert.deepEqual(offenders(/\bsendBeacon\b/), []);
    assert.deepEqual(offenders(/\bXMLHttpRequest\b/), []);
    assert.deepEqual(offenders(/\bnew\s+Request\s*\(/), []);
});

test("フォームを使わない（<form・.submit()）", () => {
    assert.deepEqual(offenders(/<form\b/i), []);
    assert.deepEqual(offenders(/\.(submit|requestSubmit)\s*\(/), []);
});

test("グローバルの fetch を呼ぶのは api.js だけ、GET 以外のメソッドを書くのも api.js だけ", () => {
    assert.deepEqual(offenders(/(^|[^.\w])fetch\s*\(/m), ["api.js"]);
    assert.deepEqual(offenders(/method\s*:\s*["'`](POST|PUT|PATCH|DELETE)/i), ["api.js"]);
});

// ---- 呼び出しの形（fetch を差し替える） ------------------------------------
const store = new Map();
globalThis.localStorage = {
    getItem: (k) => (store.has(k) ? store.get(k) : null),
    setItem: (k, v) => store.set(k, String(v)),
    removeItem: (k) => store.delete(k),
};
globalThis.sessionStorage = { getItem: () => null, setItem: () => {}, removeItem: () => {} };
const api = await import("../Sources/LibraryServer/Resources/web/api.js");

test("書き込みの要求は mode・keepalive を付けずに fetch へ渡る", async () => {
    store.set("stacknest.token", "DEVICE");
    const calls = [];
    globalThis.fetch = async (url, options) => {
        calls.push({ url, options: options || {} });
        return { ok: true, status: 200, json: async () => ({ sessionToken: "S", libraryToken: "L" }) };
    };
    api.invalidateSessionToken();
    await api.ensureSessionToken();
    await api.postProgress("u", 1, 0);
    await api.postEPUBProgress("u", 1, { spine: 0 });
    await api.postDirection("u", 1, "rtl");
    await api.postPageLayout("u", 1, 0, null);
    await api.unlockLibrary("u", "pw");

    assert.equal(calls.length, 6);
    for (const { url, options } of calls) {
        assert.notEqual((options.method || "GET").toUpperCase(), "GET", url);
        assert.equal("mode" in options, false, `${url}: mode`);
        assert.equal("keepalive" in options, false, `${url}: keepalive`);
    }
});
