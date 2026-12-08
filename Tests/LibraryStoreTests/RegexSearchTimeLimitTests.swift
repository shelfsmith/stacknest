// SPDX-License-Identifier: MIT
//
// G76 Task 2b: 1 回の検索の時間の上限。ICU の 1 回の照合の中（`.reportProgress` のブロック）で
// 締め切りを見て止め、`SearchQueryError.timedOut` に写す。上限がなければ 2 分かかる値
// （`(a|aa)+$` に `a`×40＋`b`）を、上限 0.2 秒で 1.0 秒未満に止まることを主張する。
import Testing
import Foundation
import StackroomFormat
@testable import LibraryStore

@Suite("正規表現の検索: 1 回の検索の時間の上限")
struct RegexSearchTimeLimitTests {
    private static let heavyTitle = String(repeating: "a", count: 40) + "b"
    private static let heavyQuery = "/(a|aa)+$/"
    private static let limit: TimeInterval = 0.2
    private static let maxElapsed: TimeInterval = 1.0

    private func setupDB(heavyBooks: Int = 1) throws -> Database {
        let db = try Database.openInMemory()
        try db.migrate()
        db.regexSearchTimeLimit = Self.limit
        for id in 1...heavyBooks {
            try db.insertBook(book(id: id, title: Self.heavyTitle, genre: "G"))
        }
        return db
    }

    private func book(id: Int, title: String, genre: String? = nil, path: String? = nil) -> BookRow {
        BookRow(
            id: id, title: title, author: nil, genre: genre, path: path,
            dateAdded: Date(),
            playDate: nil, bookType: 0, fileType: 0, pages: nil,
            rating: 0, unseen: false, keywordA: nil, keywordB: nil,
            keywordC: nil, neta: nil, memo: nil, series: nil
        )
    }

    /// `body` が `.timedOut` を投げることを主張し、かかった秒数を返す。
    private func expectTimedOut(_ body: () throws -> Void) -> TimeInterval {
        let start = ProcessInfo.processInfo.systemUptime
        #expect(throws: SearchQueryError.timedOut) { try body() }
        return ProcessInfo.processInfo.systemUptime - start
    }

    @Test func defaultLimitIsTwoSeconds() throws {
        let db = try Database.openInMemory()
        #expect(db.regexSearchTimeLimit == 2.0)
    }

    @Test func searchBooksStopsAtTheLimit() throws {
        let db = try setupDB()
        let elapsed = expectTimedOut {
            _ = try db.searchBooks(query: Self.heavyQuery, sidebarScope: .library)
        }
        #expect(elapsed < Self.maxElapsed, "elapsed \(elapsed)")
    }

    @Test func flagDoesNotLeakIntoNextSearch() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 2, title: "xyz ab"))
        _ = expectTimedOut {
            _ = try db.searchBooks(query: Self.heavyQuery, sidebarScope: .library)
        }
        let regex = try db.searchBooks(query: "/^x/", sidebarScope: .library)
        #expect(regex.map(\.id) == [2])
        let plain = try db.searchBooks(query: "ab", sidebarScope: .library)
        #expect(plain.map(\.id).sorted() == [1, 2])
    }

    @Test func distinctValuesStopsAtTheLimit() throws {
        let db = try setupDB()
        let elapsed = expectTimedOut {
            _ = try db.distinctValues(forColumn: "genre", query: Self.heavyQuery, sidebarScope: .library)
        }
        #expect(elapsed < Self.maxElapsed, "elapsed \(elapsed)")
        let after = try db.distinctValues(forColumn: "genre", query: "/b$/", sidebarScope: .library)
        #expect(after == ["G"])
    }

    @Test func oneLimitPerSearchAcrossRows() throws {
        let db = try setupDB(heavyBooks: 3)
        let elapsed = expectTimedOut {
            _ = try db.searchBooks(query: Self.heavyQuery, sidebarScope: .library)
        }
        #expect(elapsed < Self.maxElapsed, "elapsed \(elapsed)")
    }

    @Test func limitIsPerDatabase() throws {
        let db = try setupDB()
        let other = try Database.openInMemory()
        #expect(other.regexSearchTimeLimit == 2.0)
        #expect(db.regexSearchTimeLimit == Self.limit)
    }

    // MARK: - Minor fixes folded in from the Task 2a review

    @Test func filenameOfTrailingSlashPath() throws {
        #expect(RegexSQLFunctions.filename(of: "/a/b/MySet/") == "MySet")
        #expect(RegexSQLFunctions.filename(of: "/a/b/c.zip") == "c.zip")
        let db = try Database.openInMemory()
        try db.migrate()
        try db.insertBook(book(id: 1, title: "x", path: "/a/b/MySet/"))
        let r = try db.searchBooks(query: "filename:/^MySet$/", sidebarScope: .library)
        #expect(r.map(\.id) == [1])
    }

    @Test func regexCacheHoldsManyTermsOfOneQuery() {
        // One query can carry roughly 1,024 / 4 distinct terms; the cache must not clear inside one query.
        #expect(RegexCache.capacity >= 512)
    }
}
