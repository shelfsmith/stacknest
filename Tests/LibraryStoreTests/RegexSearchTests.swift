// SPDX-License-Identifier: MIT
//
// G76 Task 2a: 正規表現の検索の道（SQLite の関数 sn_regex / sn_regex_filename と
// searchBooks / distinctValues の分かれ道）。各試験は「当たる本」だけでなく
// 「当たってはいけない本が出ない」ことも主張する。
import Testing
import Foundation
import StackroomFormat
@testable import LibraryStore

@Suite("searchBooks / distinctValues: 正規表現の検索")
struct RegexSearchTests {
    private func setupDB() throws -> Database {
        let db = try Database.openInMemory()
        try db.migrate()
        return db
    }

    private func book(
        id: Int, title: String, author: String? = nil, genre: String? = nil,
        path: String? = nil, keywordC: String? = nil, memo: String? = nil,
        series: String? = nil, bookType: Int = 0
    ) -> BookRow {
        BookRow(
            id: id, title: title, author: author, genre: genre, path: path,
            dateAdded: Date(),
            playDate: nil, bookType: bookType, fileType: 0, pages: nil,
            rating: 0, unseen: false, keywordA: nil, keywordB: nil,
            keywordC: keywordC, neta: nil, memo: memo, series: series
        )
    }

    // MARK: - 列名なし

    @Test func unqualifiedMatchesTitle() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "Dune Messiah"))
        try db.insertBook(book(id: 2, title: "The Dune"))   // not at start → miss
        let r = try db.searchBooks(query: "/^Dune/", sidebarScope: .library)
        #expect(r.map(\.id) == [1])
    }

    @Test func unqualifiedMatchesKeywordCSeriesAndMemo() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A", keywordC: "Dune saga"))
        try db.insertBook(book(id: 2, title: "B", series: "Dune"))
        try db.insertBook(book(id: 3, title: "C", memo: "Dune memo"))
        try db.insertBook(book(id: 4, title: "D", memo: "nothing"))
        let r = try db.searchBooks(query: "/^Dune/", sidebarScope: .library)
        #expect(r.map(\.id) == [1, 2, 3])
    }

    @Test func unqualifiedMatchesFilenameButNotParentFolder() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A", path: "/books/Dune vol1.zip"))
        try db.insertBook(book(id: 2, title: "B", path: "/Dune/other.zip"))  // only the folder matches
        let r = try db.searchBooks(query: "/^Dune/", sidebarScope: .library)
        #expect(r.map(\.id) == [1])
    }

    @Test func unqualifiedIgnoresAllowsPathSearch() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A", path: "/books/Dune vol1.zip"))
        try db.insertBook(book(id: 2, title: "B", path: "/Dune/other.zip"))
        let off = try db.searchBooks(query: "/^Dune/", sidebarScope: .library)
        let on = try db.searchBooks(query: "/^Dune/", sidebarScope: .library, allowsPathSearch: true)
        #expect(off.map(\.id) == [1])
        #expect(on.map(\.id) == [1])
    }

    // MARK: - 列名あり

    @Test func qualifiedAuthorDoesNotMatchTitle() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "山の本", author: "佐藤"))
        try db.insertBook(book(id: 2, title: "海の本", author: "山田"))
        let r = try db.searchBooks(query: "author:/^山/", sidebarScope: .library)
        #expect(r.map(\.id) == [2])
    }

    @Test func twoTermsAreANDed() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "Dune", author: "Herbert"))
        try db.insertBook(book(id: 2, title: "Dune", author: "Lynch"))
        try db.insertBook(book(id: 3, title: "Other", author: "Herbert"))
        let r = try db.searchBooks(query: "title:/dune/ author:/herb/", sidebarScope: .library)
        #expect(r.map(\.id) == [1])
    }

    @Test func caseInsensitive() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "Dune"))
        try db.insertBook(book(id: 2, title: "Other"))
        let r = try db.searchBooks(query: "/dune/", sidebarScope: .library)
        #expect(r.map(\.id) == [1])
    }

    @Test func filenameMatchesNFDPathWithNFCPattern() throws {
        let db = try setupDB()
        let nfd = "/x/ガ.zip".decomposedStringWithCanonicalMapping
        // String == is canonical-equivalence; compare scalars to be sure the stored path is NFD.
        #expect(nfd.unicodeScalars.count == "/x/ガ.zip".precomposedStringWithCanonicalMapping.unicodeScalars.count + 1)
        try db.insertBook(book(id: 1, title: "A", path: nfd))
        try db.insertBook(book(id: 2, title: "B", path: "/x/カ.zip"))
        let r = try db.searchBooks(query: "filename:/ガ/", sidebarScope: .library)
        #expect(r.map(\.id) == [1])
    }

    // MARK: - path:

    @Test func pathNotAllowedByDefault() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A", path: "/フォルダ/a.zip"))
        #expect(throws: SearchQueryError.pathNotAllowed) {
            try db.searchBooks(query: "path:/フォルダ/", sidebarScope: .library)
        }
    }

    @Test func pathAllowedMatchesParentFolder() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A", path: "/フォルダ/a.zip"))
        try db.insertBook(book(id: 2, title: "B", path: "/other/b.zip"))
        let r = try db.searchBooks(query: "path:/フォルダ/", sidebarScope: .library,
                                   allowsPathSearch: true)
        #expect(r.map(\.id) == [1])
    }

    // MARK: - scope・filter・browser との AND

    @Test func shelfScopeExcludesOutsideBooks() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "Dune 1"))
        try db.insertBook(book(id: 2, title: "Dune 2"))   // matches but not in shelf
        try db.insertBook(book(id: 3, title: "Other"))    // in shelf but no match
        try db.insertPlaylist(PlaylistRecord(title: "Mix", type: 0, items: [1, 3]))
        guard let shelfID = try db.fetchAllShelves().first?.id else {
            Issue.record("no shelf"); return
        }
        let r = try db.searchBooks(query: "/dune/", sidebarScope: .shelf(playlistID: shelfID))
        #expect(r.map(\.id) == [1])
    }

    @Test func filterExcludesOutsideBooks() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "Dune 1", bookType: 1))
        try db.insertBook(book(id: 2, title: "Dune 2", bookType: 2))  // filtered out
        var f = FilterState()
        f.bookTypes = [1]
        let r = try db.searchBooks(query: "/dune/", sidebarScope: .library, filter: f)
        #expect(r.map(\.id) == [1])
    }

    @Test func browserConstraintExcludesOutsideBooks() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "Dune 1", genre: "SF"))
        try db.insertBook(book(id: 2, title: "Dune 2", genre: "漫画"))  // browser excludes
        try db.insertBook(book(id: 3, title: "Other", genre: "SF"))     // no match
        let r = try db.searchBooks(query: "/dune/", sidebarScope: .library,
                                   browserConstraints: [(column: "genre", value: "SF")])
        #expect(r.map(\.id) == [1])
    }

    // MARK: - distinctValues

    @Test func distinctValuesNarrowedByRegex() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A", genre: "少年漫画"))
        try db.insertBook(book(id: 2, title: "B", genre: "小説"))
        try db.insertBook(book(id: 3, title: "C", genre: "漫画"))
        let v = try db.distinctValues(forColumn: "genre", query: "/漫画/", sidebarScope: .library)
        #expect(v == ["少年漫画", "漫画"])
    }

    @Test func distinctValuesKeepsScope() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "Dune", genre: "SF"))
        try db.insertBook(book(id: 2, title: "Dune", genre: "漫画"))   // outside shelf
        try db.insertPlaylist(PlaylistRecord(title: "Mix", type: 0, items: [1]))
        guard let shelfID = try db.fetchAllShelves().first?.id else {
            Issue.record("no shelf"); return
        }
        let v = try db.distinctValues(forColumn: "genre", query: "/dune/",
                                      sidebarScope: .shelf(playlistID: shelfID))
        #expect(v == ["SF"])
    }

    @Test func distinctValuesPathNotAllowedByDefault() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A", genre: "SF", path: "/フォルダ/a.zip"))
        #expect(throws: SearchQueryError.pathNotAllowed) {
            try db.distinctValues(forColumn: "genre", query: "path:/フォルダ/", sidebarScope: .library)
        }
        let v = try db.distinctValues(forColumn: "genre", query: "path:/フォルダ/",
                                      sidebarScope: .library, allowsPathSearch: true)
        #expect(v == ["SF"])
    }

    // MARK: - エラー

    @Test func invalidPatternThrowsSearchQueryError() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "A"))
        do {
            _ = try db.searchBooks(query: "/(ab/", sidebarScope: .library)
            Issue.record("expected throw")
        } catch let e as SearchQueryError {
            guard case .invalidPattern = e else {
                Issue.record("unexpected \(e)"); return
            }
        }
    }

    // MARK: - 全ての開き方で関数が登録される

    @Test func regexWorksOnOpenFileAndOpenExisting() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("regex-search-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("lib.sqlite")

        do {
            let db = try Database.openFile(at: url, mode: .createOrFail)
            try db.migrate()
            try db.insertBook(book(id: 1, title: "Dune"))
            try db.insertBook(book(id: 2, title: "Other"))
            #expect(try db.searchBooks(query: "/^dun/", sidebarScope: .library).map(\.id) == [1])
            db.close()
        }
        let db2 = try Database.openExisting(at: url)
        #expect(try db2.searchBooks(query: "/^dun/", sidebarScope: .library).map(\.id) == [1])
        db2.close()
    }

    // MARK: - 普通の検索の回帰

    @Test func plainSearchUnchanged() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "abcdef"))
        try db.insertBook(book(id: 2, title: "xyz"))
        #expect(try db.searchBooks(query: "ab", sidebarScope: .library).map(\.id) == [1])
        #expect(try db.searchBooks(query: "abc", sidebarScope: .library).map(\.id) == [1])
        #expect(try db.searchBooks(query: "#2", sidebarScope: .library).map(\.id) == [2])
    }

    // MARK: - 最大の検索（final review）

    /// 1 項 3 文字の `/a/` を 256 項（空白を入れて 1,023 文字、全体の上限 1,024 以内）。列名なしの項は 10 列の OR に
    /// なるので、SQLite の式の深さや変数の数の上限に当たらずに返ることを主張する（searchBooks・distinctValues とも）。
    @Test func maximalQueryOfManyShortTermsReturnsNormally() throws {
        let db = try setupDB()
        try db.insertBook(book(id: 1, title: "abc", genre: "G1"))
        try db.insertBook(book(id: 2, title: "xyz", genre: "G2"))
        let query = Array(repeating: "/a/", count: 256).joined(separator: " ")
        #expect(query.count <= RegexSearchQuery.maxQueryLength)
        #expect(try RegexSearchQuery.parse(query)?.count == 256)
        let r = try db.searchBooks(query: query, sidebarScope: .library)
        #expect(r.map(\.id) == [1])
        let genres = try db.distinctValues(forColumn: "genre", query: query, sidebarScope: .library)
        #expect(genres == ["G1"])
        // The same with field-qualified terms (one column per term).
        let qualified = Array(repeating: "title:/a/", count: 102).joined(separator: " ")
        #expect(qualified.count <= RegexSearchQuery.maxQueryLength)
        #expect(try db.searchBooks(query: qualified, sidebarScope: .library).map(\.id) == [1])
    }
}
