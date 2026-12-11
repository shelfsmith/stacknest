// SPDX-License-Identifier: MIT
// The subtitle of a library card: a dash for libraries with a lock set (the server returns 0
// for them), the book count otherwise.
import { test } from "node:test";
import assert from "node:assert/strict";
import { librarySubtitle } from "../Sources/LibraryServer/Resources/web/app.js";
import { __setLangForTesting } from "../Sources/LibraryServer/Resources/web/i18n.js";

test("locked library shows a dash instead of a count", () => {
    assert.equal(librarySubtitle({ locked: true, bookCount: 0 }), "—");
    assert.equal(librarySubtitle({ locked: true, bookCount: 7 }), "—");
});

test("unlocked library shows the count", () => {
    __setLangForTesting("ja");
    assert.equal(librarySubtitle({ locked: false, bookCount: 3 }), "3 冊");
    assert.equal(librarySubtitle({ locked: false }), "0 冊");
    __setLangForTesting("en");
    assert.equal(librarySubtitle({ locked: false, bookCount: 1 }), "1 book");
});
