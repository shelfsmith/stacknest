// SPDX-License-Identifier: MIT
//
// G76 Task 2b: 1 回の検索の時間の上限。ICU の 1 回の照合の中（`.reportProgress` のブロック）で
// 締め切りを見て止め、`SearchQueryError.timedOut` に写す。上限がなければ 2 分かかる値
// （`(a|aa)+$` に `a`×40＋`b`）を、上限 0.2 秒で 3.0 秒未満に止まることを主張する（並列の試験の負荷で
// 揺れても落ちない幅。上限がなければ 2 分ほどかかるので、止まったかどうかの区別は変わらない）。
import Testing
import Foundation
import StackroomFormat
@testable import LibraryStore

@Suite("正規表現の検索: 1 回の検索の時間の上限")
struct RegexSearchTimeLimitTests {
    private static let heavyTitle = String(repeating: "a", count: 40) + "b"
    private static let heavyQuery = "/(a|aa)+$/"
    private static let limit: TimeInterval = 0.2
    private static let maxElapsed: TimeInterval = 3.0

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
        // Follow-up searches get the normal limit so parallel test load cannot time them out.
        db.regexSearchTimeLimit = 2.0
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
        db.regexSearchTimeLimit = 2.0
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

    @Test func regexCacheKeepsFirstPatternAcrossManyTerms() throws {
        // A fresh cache (the shared one is used by parallel tests): after more distinct patterns than one
        // query can carry (~256), the first is still the same cached object (no clear in between).
        let cache = RegexCache()
        let first = try cache.regex(for: "^p0$")
        for i in 1...300 { _ = try cache.regex(for: "^p\(i)$") }
        #expect(try cache.regex(for: "^p0$") === first)
    }

    // MARK: - Strengthened from the Task 2b review

    /// Each row alone finishes well under the limit (`a`×23＋`b` takes tens of ms); only the deadline shared by
    /// all rows of one search can stop it. Without sharing, 300 rows would run for several seconds (well past
    /// `maxElapsed`) and not time out; with it, the search stops at the 0.1 s limit.
    @Test func limitIsCumulativeAcrossRows() throws {
        let db = try Database.openInMemory()
        try db.migrate()
        db.regexSearchTimeLimit = 0.1
        let title = String(repeating: "a", count: 23) + "b"
        for id in 1...300 { try db.insertBook(book(id: id, title: title)) }
        let elapsed = expectTimedOut {
            _ = try db.searchBooks(query: Self.heavyQuery, sidebarScope: .library)
        }
        #expect(elapsed < Self.maxElapsed, "elapsed \(elapsed)")
    }

    @Test func matchesThrowsAtOnceWhenTheFlagIsSet() throws {
        let context = RegexSearchContext()
        context.begin()
        defer { context.end() }
        context.markTimedOut()
        // A trivial pattern that would match: the flag alone must stop it before matching.
        #expect(throws: SearchQueryError.timedOut) {
            _ = try RegexSQLFunctions.matches(pattern: "a", in: "a", context: context)
        }
    }

    @Test func runRethrowsOtherErrorsUnchanged() {
        struct Dummy: Error, Equatable {}
        let context = RegexSearchContext()
        #expect(throws: Dummy()) {
            _ = try context.run { () throws -> Int in throw Dummy() }
        }
        #expect(context.timedOut == false)
    }

    @Test func runMapsToTimedOutWhenTheFlagIsSet() {
        struct Dummy: Error {}
        let context = RegexSearchContext()
        #expect(throws: SearchQueryError.timedOut) {
            _ = try context.run { () throws -> Int in
                context.markTimedOut()
                throw Dummy()
            }
        }
    }

    // MARK: - Codex review of 0.18.2 (P2): NULL values and a fetch that finishes after the deadline

    /// A NULL value is skipped without matching, but must still honour the deadline: a field-qualified
    /// search over a mostly empty column (memo) would otherwise run past the limit unchecked.
    @Test func nullValueChecksTheDeadline() throws {
        let context = RegexSearchContext()
        context.timeLimit = 0
        context.begin()
        defer { context.end() }
        #expect(throws: SearchQueryError.timedOut) {
            _ = try RegexSQLFunctions.evaluate(["a".databaseValue, .null], context: context, transform: { $0 })
        }
        #expect(context.timedOut)
    }

    /// A body that returns normally after the deadline is a timeout, not a success.
    @Test func runRejectsASuccessPastTheDeadline() {
        let context = RegexSearchContext()
        context.timeLimit = 0
        #expect(throws: SearchQueryError.timedOut) {
            _ = try context.run { () throws -> Int in 1 }
        }
    }

    @Test func runAcceptsASuccessWithinTheDeadline() throws {
        let context = RegexSearchContext()
        #expect(try context.run { () throws -> Int in 1 } == 1)
    }

    /// End to end: every memo is NULL, so no value is ever matched; a zero limit must still time out.
    @Test func fieldSearchOverNullColumnStopsAtTheLimit() throws {
        let db = try Database.openInMemory()
        try db.migrate()
        for id in 1...50 { try db.insertBook(book(id: id, title: "t\(id)")) }
        db.regexSearchTimeLimit = 0
        #expect(throws: SearchQueryError.timedOut) {
            _ = try db.searchBooks(query: "memo:/x/", sidebarScope: .library)
        }
        db.regexSearchTimeLimit = 2.0
        #expect(try db.searchBooks(query: "memo:/x/", sidebarScope: .library).isEmpty)
    }
}
