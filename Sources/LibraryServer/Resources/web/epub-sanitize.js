// SPDX-License-Identifier: MIT
// StackNest Web — EPUB の章の中身の掃除と外部リンクの判定（純粋な関数。epub-reader.js から使う）。
// foliate-js の transformTarget（data・load イベント）に受け手を足し、CSS・画像・フォント・音声・動画
// 以外の資源から script 要素・on… 属性・javascript:／data:text/html の URL を落とす。
// 読めない文書や例外のときは手を付けずに返す（本が読めなくなる方を避ける）。

/// 型を小文字にし、`;` 以降のパラメータと前後の空白を落とす。
export function normalizeMediaType(type) {
    return String(type ?? "").split(";")[0].trim().toLowerCase();
}

const PASSTHROUGH_PREFIXES = ["font/", "application/font-", "application/x-font-", "audio/", "video/"];

/// 掃除せずに通す型（CSS・ラスタ画像・フォント・音声・動画）なら true。SVG は文書として扱う。
export function isPassthroughType(type) {
    const t = normalizeMediaType(type);
    if (t === "text/css" || t === "application/vnd.ms-opentype") return true;
    if (t.startsWith("image/")) return t !== "image/svg+xml";
    return PASSTHROUGH_PREFIXES.some((p) => t.startsWith(p));
}

const XML_PARSE_TYPES = new Set(["application/xhtml+xml", "image/svg+xml", "application/xml", "text/xml"]);

/// DOMParser に渡す型。HTML は text/html、既知の XML 系はそのまま、ほかは application/xml で読む。
function parseTypeFor(type) {
    const t = normalizeMediaType(type);
    if (t === "text/html") return "text/html";
    if (XML_PARSE_TYPES.has(t)) return t;
    return "application/xml";
}

const URL_ATTRS = new Set(["href", "src", "action", "formaction"]);

// Names may carry a prefix (svg:script, xlink:href) that HTML parsing keeps in localName.
const baseName = (name) => String(name ?? "").toLowerCase().split(":").pop();

function isBlockedURL(value) {
    // Browsers ignore whitespace and control characters inside the scheme.
    const v = String(value ?? "").replace(/[\u0000- ]/g, "").toLowerCase();
    return v.startsWith("javascript:") || v.startsWith("data:text/html");
}

function hasParserError(el) {
    if (baseName(el.localName) === "parsererror") return true;
    for (const child of Array.from(el.children ?? [])) if (hasParserError(child)) return true;
    return false;
}

function cleanElement(el) {
    if (baseName(el.localName) === "script") {
        el.remove();
        return;
    }
    for (const attr of Array.from(el.attributes ?? [])) {
        // Namespace declarations (xmlns, xmlns:prefix) are kept whatever the prefix is.
        if (/^xmlns(:|$)/i.test(String(attr.name ?? ""))) continue;
        const name = baseName(attr.localName ?? attr.name);
        if (name.startsWith("on") || (URL_ATTRS.has(name) && isBlockedURL(attr.value))) {
            el.removeAttributeNode(attr);
        }
    }
    for (const child of Array.from(el.children ?? [])) cleanElement(child);
}

const defaultDOM = {
    parse: (text, type) => new DOMParser().parseFromString(text, type),
    serialize: (doc) => new XMLSerializer().serializeToString(doc),
};

/// 文書（XHTML・HTML・SVG・XML）から script 要素・on… 属性・javascript:／data:text/html の URL を落として
/// 直列化し直す。読めない文書（parsererror）や例外のときは `text` をそのまま返す。
/// `dom` は DOMParser・XMLSerializer の代わり（試験用）。
export function sanitizeMarkup(text, type, dom = defaultDOM) {
    try {
        const doc = dom.parse(text, parseTypeFor(type));
        const root = doc?.documentElement;
        if (!root || hasParserError(root)) return text;
        cleanElement(root);
        return dom.serialize(doc);
    } catch {
        return text;
    }
}

/// foliate の本（view.book）の transformTarget に受け手を足す。最初の章を読む前に呼ぶ。
export function installSanitizer(book) {
    const target = book?.transformTarget;
    if (!target) return;
    target.addEventListener("data", (e) => {
        const detail = e.detail;
        if (!detail || isPassthroughType(detail.type)) return;
        const type = detail.type;
        detail.data = Promise.resolve(detail.data).then(async (d) => {
            const isString = typeof d === "string";
            const text = isString ? d : await d.text();
            const out = sanitizeMarkup(text, type);
            // Keep the original bytes when nothing was parsed (e.g. binary data under an unexpected type).
            return !isString && out === text ? d : out;
        });
    });
    target.addEventListener("load", (e) => {
        if (e.detail?.isScript) e.detail.allow = false;
    });
}

/// 外部リンクとして開いてよい URL（http・https）ならその文字列を、ほかは null を返す。
export function externalLinkTarget(href) {
    try {
        const protocol = new URL(href).protocol;
        return protocol === "http:" || protocol === "https:" ? href : null;
    } catch {
        return null;
    }
}
