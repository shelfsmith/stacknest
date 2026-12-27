// SPDX-License-Identifier: MIT
// 解錠の画面: 施錠した書庫で開き、送った結果（パスワード違い・ほかの理由・解錠できた）ごとの文と画面を確かめる。
// app.js を小さな DOM の代わりの上で起動する。
import { test } from "node:test";
import assert from "node:assert/strict";

class FakeNode extends EventTarget {
    constructor(tag) {
        super();
        Object.assign(this, { tag, nodeType: 1, childNodes: [], parent: null, className: "", dataset: {},
            hidden: false, value: "", style: { setProperty() {} }, classList: { add() {}, remove() {}, toggle() {} } });
    }
    get firstChild() { return this.childNodes[0] || null; }
    get textContent() { return this.childNodes.map((c) => c.textContent).join(""); }
    set textContent(v) { this.replaceChildren(...(v === "" ? [] : [textNode(String(v))])); }
    append(...nodes) { for (const n of nodes) this.insertBefore(typeof n === "string" ? textNode(n) : n, null); }
    appendChild(n) { this.append(n); return n; }
    insertBefore(n, ref) {
        n.remove?.();
        this.childNodes.splice(ref ? this.childNodes.indexOf(ref) : this.childNodes.length, 0, n);
        n.parent = this;
    }
    replaceChildren(...nodes) { for (const c of [...this.childNodes]) c.remove(); this.append(...nodes); }
    removeChild(n) { n.remove(); }
    remove() {
        if (this.parent) this.parent.childNodes = this.parent.childNodes.filter((c) => c !== this);
        this.parent = null;
    }
    setAttribute(k, v) { this[k] = v; }
    focus() {}
    find(match) {
        for (const c of this.childNodes) {
            if (c.nodeType !== 1) continue;
            const hit = match(c) ? c : c.find(match);
            if (hit) return hit;
        }
        return null;
    }
}
const textNode = (s) => {
    const n = new FakeNode("#text");
    n.nodeType = 3;
    Object.defineProperty(n, "textContent", { value: s });
    return n;
};
const hasClass = (c) => (n) => n.className.split(" ").includes(c);
const body = new FakeNode("body");
for (const id of ["app", "back-btn", "app-title", "toast-host"]) body.append(Object.assign(new FakeNode("div"), { id }));

const storage = () => {
    const m = new Map();
    return {
        get length() { return m.size; }, key: (i) => [...m.keys()][i] ?? null, getItem: (k) => m.get(k) ?? null,
        setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k),
    };
};
const window = Object.assign(new EventTarget(), {
    innerWidth: 1000, scrollY: 0, scrollTo() {}, matchMedia: () => ({ matches: false }),
});
let hash = "#/libraries";
Object.assign(globalThis, {
    window, localStorage: storage(), sessionStorage: storage(),
    document: Object.assign(new EventTarget(), {
        body, documentElement: { style: { setProperty() {} }, clientWidth: 1000 }, visibilityState: "visible",
        getElementById: (id) => body.find((n) => n.id === id), createElement: (tag) => new FakeNode(tag),
        createElementNS: (_ns, tag) => new FakeNode(tag), createTextNode: textNode,
        querySelector: () => null, querySelectorAll: () => [],
    }),
    location: {
        get hash() { return hash; },
        set hash(v) { hash = v; setImmediate(() => window.dispatchEvent(new Event("hashchange"))); },
        search: "", pathname: "/", replace() {}, reload() {},
    },
    EventSource: class extends EventTarget { close() {} },
    requestAnimationFrame: (fn) => setImmediate(fn), cancelAnimationFrame: clearImmediate,
});

let unlock;   // 解錠の要求への応答
let sent = [];
globalThis.fetch = async (url, options) => {
    const reply = (status, value, headers) => new Response(JSON.stringify(value), { status, headers });
    if (url.endsWith("/session")) return reply(200, { sessionToken: "S", expiresIn: 1800 });
    if (url.endsWith("/libraries")) return reply(200, []);
    if (url.endsWith("/unlock")) { sent.push(options.body); return reply(...unlock); }
    return reply(403, {}, { "X-Library-Locked": "1" });
};
localStorage.setItem("stacknest.token", "T");
await import("../Sources/LibraryServer/Resources/web/app.js");
const { t } = await import("../Sources/LibraryServer/Resources/web/i18n.js");
const { libToken } = await import("../Sources/LibraryServer/Resources/web/api.js");
const flush = async () => { for (let i = 0; i < 60; i++) await new Promise((r) => setImmediate(r)); };
document.dispatchEvent(new Event("DOMContentLoaded"));
await flush();

const OTHER = "解錠できませんでした。パスワードか、接続先の設定を確かめてください";
for (const [i, [name, reply, text]] of [
    ["パスワード違い", [403, {}, { "X-StackNest-Refusal": "password" }], "パスワードが違います"],
    ["ほかの理由の 403", [403, {}], OTHER],
    ["鍵の無い 200", [200, {}], OTHER],
    ["解錠できた", [200, { libraryToken: "K" }], null],
].entries()) {
    test(`解錠の画面: ${name}`, async () => {
        const uuid = `U${i}`;
        location.hash = `#/lib/${uuid}`;
        await flush();
        const overlay = body.find(hasClass("modal-overlay"));
        assert.ok(overlay, "解錠の画面が出る");
        document.getElementById("lib-password").value = "pw";
        unlock = reply;
        sent = [];
        overlay.find(hasClass("modal")).dispatchEvent(new Event("submit", { cancelable: true }));
        await flush();
        assert.deepEqual(sent, ['{"password":"pw"}']);
        const line = overlay.find(hasClass("modal-error"));
        assert.equal(line.hidden, text === null);
        assert.equal(line.textContent, text === null ? "" : t(text));
        // 閉じるのは解錠できたときだけ。
        assert.equal(overlay.parent === null, text === null);
        if (text) assert.equal(libToken(uuid), null);
    });
}
