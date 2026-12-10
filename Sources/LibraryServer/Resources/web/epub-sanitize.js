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

function containsElementNamed(node, localName) {
    for (const child of Array.from(node.children ?? [])) {
        if (child.localName === localName || containsElementNamed(child, localName)) return true;
    }
    return false;
}

/// XML として読んで parsererror 要素があるとき、それが読み込みの失敗か本の中身かを見分ける。
/// 本の中の名前を別の名前に置き換えて読み直し、それでも parsererror が出れば読み込みの失敗。
function isParseFailure(text, parseType, dom) {
    const renamed = `parsererror-${Math.random().toString(36).slice(2)}`;
    const probe = dom.parse(text.split("parsererror").join(renamed), parseType);
    return !probe?.documentElement || containsElementNamed(probe, "parsererror");
}

const ANIMATION_ELEMENTS = new Set(["animate", "set", "animatemotion", "animatetransform"]);
const DROPPED_ATTRS = new Set(["srcdoc", "shadowrootmode", "shadowroot"]);

function isBlockedElement(el) {
    const name = baseName(el.localName);
    if (name === "script") return true;
    if (ANIMATION_ELEMENTS.has(name)) {
        const target = Array.from(el.attributes ?? [])
            .find((a) => baseName(a.localName ?? a.name) === "attributename");
        const animated = baseName(target?.value);
        return animated === "href" || animated.startsWith("on");
    }
    return false;
}

function cleanAttributes(el) {
    for (const attr of Array.from(el.attributes ?? [])) {
        // Namespace declarations (xmlns, xmlns:prefix) are kept whatever the prefix is.
        if (/^xmlns(:|$)/i.test(String(attr.name ?? ""))) continue;
        const name = baseName(attr.localName ?? attr.name);
        if (name.startsWith("on") || DROPPED_ATTRS.has(name)
            || (URL_ATTRS.has(name) && isBlockedURL(attr.value))) {
            el.removeAttributeNode(attr);
        }
    }
}

// Walks childNodes (not only children) so that comments are seen, and template contents too.
function cleanChildren(node, isHTML) {
    for (const child of Array.from(node.childNodes ?? [])) {
        if (child.nodeType === 8) {
            // An HTML document read here (scripting off) and in the reader (scripting on) can
            // split comments differently, so comments are not kept in HTML documents.
            if (isHTML) node.removeChild(child);
        } else if (child.nodeType === 1) {
            if (isBlockedElement(child)) {
                node.removeChild(child);
                continue;
            }
            cleanAttributes(child);
            if (child.content?.childNodes) cleanChildren(child.content, isHTML);   // template (meta.content is a string)
            cleanChildren(child, isHTML);
        }
    }
}

const defaultDOM = {
    parse: (text, type) => new DOMParser().parseFromString(text, type),
    serialize: (doc) => new XMLSerializer().serializeToString(doc),
};

/// 文書（XHTML・HTML・SVG・XML）から script 要素・on… 属性・javascript:／data:text/html の URL・srcdoc・
/// href や on… を書き換える SVG のアニメーションを落として直列化し直す。HTML の文書ではコメントも落とす。
/// 読めない文書（parsererror）や例外のときは `text` をそのまま返す。
/// `dom` は DOMParser・XMLSerializer の代わり（試験用）。
export function sanitizeMarkup(text, type, dom = defaultDOM) {
    try {
        const parseType = parseTypeFor(type);
        const isHTML = parseType === "text/html";
        const doc = dom.parse(text, parseType);
        if (!doc?.documentElement) return text;
        if (!isHTML && containsElementNamed(doc, "parsererror") && isParseFailure(text, parseType, dom)) return text;
        cleanChildren(doc, isHTML);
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
        // Only a rejection of the original data stays a rejection; anything else falls back to `d`.
        detail.data = Promise.resolve(detail.data).then(async (d) => {
            const isString = typeof d === "string";
            if (!isString && typeof d?.text !== "function") return d;   // e.g. null for a missing file
            try {
                const text = isString ? d : await d.text();
                const out = sanitizeMarkup(text, type);
                // Keep the original bytes when nothing was parsed (e.g. binary data under an unexpected type).
                return !isString && out === text ? d : out;
            } catch {
                return d;
            }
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
