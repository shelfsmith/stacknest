// SPDX-License-Identifier: MIT
// リーダーの hash（#/lib/<uuid>/read/<bookId>?…）の判定。reader.js と epub-reader.js が使う。
// app.js から import しない（app.js → reader.js の循環になるため）。

/// hash がこの本のリーダーを指すか。app.js の parseRoute と同じ読み方で比べる
/// （区切りの uuid は復号し、本の番号は Number にする。`read/01` は本 1、番号でない区切りは NaN）。
/// parseRoute の読み方を変えるときは、ここも合わせる。uuid が復号できない hash は false。
export function isReaderHash(hash, uuid, bookId) {
    const [path] = hash.replace(/^#\/?/, "").split("?");
    const segments = path.split("/").filter(Boolean);
    if (segments[0] !== "lib" || !segments[1] || segments[2] !== "read" || !segments[3]) return false;
    try {
        return decodeURIComponent(segments[1]) === uuid && Object.is(Number(segments[3]), bookId);
    } catch {
        return false;
    }
}
