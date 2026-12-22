// SPDX-License-Identifier: MIT
import Foundation
import struct GRDB.Configuration
import class GRDB.DatabaseQueue
import StackroomFormat
import Testing
@testable import LibraryStore

/// 件数だけを数える `countBooks` は、一覧の行数と同じ値を返す。
@Suite("Counting books without loading them")
struct BookCountTests {
    private func makeDB(bookCount: Int) throws -> Database {
        let db = try Database.openInMemory()
        try db.migrate()
        try insertBooks(bookCount, into: db)
        return db
    }

    private func insertBooks(_ count: Int, into db: Database) throws {
        for i in 1...count {
            try db.insertBook(BookRecord(id: i, title: "Book \(i)", dateAdded: Date(), myRate: i % 6))
        }
    }

    private func expectCount(_ expected: Int, _ scope: SidebarScope, _ db: Database,
                             sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try db.searchBooks(query: "", sidebarScope: scope).count == expected, sourceLocation: sourceLocation)
        #expect(try db.countBooks(sidebarScope: scope) == expected, sourceLocation: sourceLocation)
    }

    private func ratingRule(_ op: SmartShelfRule.Operator, _ value: Int) -> SmartShelfRule {
        SmartShelfRule(id: UUID(), field: .rating, op: op, value: .int(value))
    }

    @Test func manualAndFavoriteShelves() throws {
        let db = try makeDB(bookCount: 5)
        let shelf = try db.createUserShelf(title: "Manual")
        let empty = try db.createUserShelf(title: "Empty")
        let favorites = try db.ensureFavoritesShelf()
        try db.appendBooksToShelf(playlistID: shelf, bookIDs: [1, 2, 3])
        try db.appendBooksToShelf(playlistID: favorites, bookIDs: [4])
        try expectCount(3, .shelf(playlistID: shelf), db)
        try expectCount(0, .shelf(playlistID: empty), db)
        try expectCount(1, .favorites(playlistID: favorites), db)
    }

    /// 取り込んだ棚は同じ本を 2 回持てる。一覧に 2 行出るので、件数も 2 と数える。
    @Test func shelfHoldingTheSameBookTwice() throws {
        let db = try makeDB(bookCount: 2)
        try db.insertPlaylist(PlaylistRecord(title: "Imported", type: 0, items: [1, 1, 2], conditions: nil))
        let shelf = try #require(try db.fetchAllShelves().first).id
        try expectCount(3, .shelf(playlistID: shelf), db)
    }

    @Test func smartShelves() throws {
        let db = try makeDB(bookCount: 8)   // ratings: 1 2 3 4 5 0 1 2
        let all = try db.createSmartShelf(title: "All", conditions: SmartShelfConditions(
            match: .all, rules: [ratingRule(.gte, 2), ratingRule(.lte, 4)]))
        let any = try db.createSmartShelf(title: "Any", conditions: SmartShelfConditions(
            match: .any, rules: [ratingRule(.eq, 0), ratingRule(.eq, 5)]))
        let noRules = try db.createSmartShelf(title: "None", conditions: SmartShelfConditions(match: .all, rules: []))
        try expectCount(4, .smartShelf(playlistID: all), db)
        try expectCount(2, .smartShelf(playlistID: any), db)
        try expectCount(0, .smartShelf(playlistID: noRules), db)
    }

    @Test func libraryAndRecent() throws {
        let db = try makeDB(bookCount: 3)
        try db.insertBook(BookRecord(id: 4, title: "Old", dateAdded: Date(timeIntervalSinceNow: -30 * 86_400)))
        try expectCount(4, .library, db)
        try expectCount(3, .recent(days: 7), db)
    }

    /// 本の無い所属の行は、一覧に出ないので数えない。
    @Test func membershipRowsWithoutABook() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("book-count-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
        }
        let shelf: Int64
        do {
            let db = try Database.openFile(at: url, mode: .createOrFail)
            defer { db.close() }
            try db.migrate()
            try insertBooks(3, into: db)
            shelf = try db.createUserShelf(title: "Manual")
            try db.appendBooksToShelf(playlistID: shelf, bookIDs: [1, 2, 3])
        }
        // The app's own connections enforce foreign keys, so remove the book through one that does not.
        do {
            var configuration = Configuration()
            configuration.foreignKeysEnabled = false
            let raw = try DatabaseQueue(path: url.path, configuration: configuration)
            try raw.write { try $0.execute(sql: "DELETE FROM book WHERE id = 3") }
            try raw.close()
        }
        let db = try Database.openExisting(at: url)
        defer { db.close() }
        #expect(try db.fetchPlaylistBookCount(playlistID: shelf) == 3)
        try expectCount(2, .shelf(playlistID: shelf), db)
    }

    @Test func shelfLimitCoversEveryKindOfShelf() throws {
        let db = try makeDB(bookCount: 1)
        _ = try db.ensureFavoritesShelf()
        try db.insertPlaylist(PlaylistRecord(title: "Imported", type: 0, items: [], conditions: nil))
        let noRules = SmartShelfConditions(match: .all, rules: [])
        _ = try db.createUserShelf(title: "Third", maxShelves: 3)
        #expect(throws: ShelfLimitError.tooMany) { try db.createUserShelf(title: "Fourth", maxShelves: 3) }
        #expect(throws: ShelfLimitError.tooMany) {
            try db.createSmartShelf(title: "Fourth", conditions: noRules, maxShelves: 3)
        }
        #expect(try db.fetchPlaylistCount() == 3)
        _ = try db.createSmartShelf(title: "Fourth", conditions: noRules, maxShelves: 4)
        // Without a limit nothing is refused.
        _ = try db.createUserShelf(title: "Fifth")
        #expect(try db.fetchPlaylistCount() == 5)
    }
}
