// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryStore
import StackroomFormat
@testable import StackNest

/// G76 Task 5（spec §4.7・§4.9）: 手元のアプリの検索欄の正規表現。
/// 書き間違いはアラートにせず `searchError` に文を出し、一覧と Browser pane は最後に通った検索語（`acceptedSearchQuery`）で引く。
/// 失敗した語は `searchQuery` が変わるまで試し直さない。正規表現の書き方のときだけ 0.3 秒の打ち終わり待ちにする。
@Suite("G76: 検索欄の正規表現のエラーと打ち終わり待ち")
@MainActor
struct SearchQueryErrorDisplayTests {
    /// 打ち終わり待ちの眠りの代わり。呼ばれた長さを記録し、`release()` まで戻らない。
    @MainActor
    final class SleepGate {
        var durations: [Duration] = []
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func sleep(_ d: Duration) async {
            durations.append(d)
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            let w = waiters
            waiters = []
            for c in w { c.resume() }
        }
    }

    struct Fixture {
        let state: AppState
        let db: Database
        let dune1: Int
        let dune2: Int
        let foundation: Int
        let xfiles: Int
        let shelfA: Int64
        let shelfB: Int64
    }

    private func book(_ title: String, author: String, path: String) -> BookRecord {
        BookRecord(id: 0, title: title, author: author, genre: "SF", path: path,
                   dateAdded: Date(timeIntervalSince1970: 1_000))
    }

    /// 本 4 冊（Dune 2 冊・Foundation・path に xfiles を含む 1 冊）と棚 2 つ（A: Dune 1・Foundation、B: Dune 2）。
    /// 打ち終わり待ちはすぐ明ける眠りにする（待ちそのものは `regexQueriesWaitForTheDebounce` で確かめる）。
    private func makeFixture() throws -> Fixture {
        let db = try Database.openInMemory()
        try db.migrate()
        let d1 = try db.insertBookReturningID(book("Dune", author: "Herbert", path: "/lib/a/dune1.zip"))
        let d2 = try db.insertBookReturningID(book("Dune Messiah", author: "Herbert", path: "/lib/b/dune2.zip"))
        let f = try db.insertBookReturningID(book("Foundation", author: "Asimov", path: "/lib/c/foundation.zip"))
        let x = try db.insertBookReturningID(book("Case Files", author: "Mulder", path: "/lib/xfiles/case.zip"))
        let a = try db.createUserShelf(title: "A")
        let b = try db.createUserShelf(title: "B")
        try db.appendBooksToShelf(playlistID: a, bookIDs: [d1, f])
        try db.appendBooksToShelf(playlistID: b, bookIDs: [d2])
        let state = AppState(bundleURL: URL(fileURLWithPath: "/tmp/g76-search-error.stacknest"))
        state.database = db
        state.librarySettings = try LibrarySettings(database: db)
        state.searchDebounceSleep = { _ in }
        try state.refreshDisplayedBooks()
        return Fixture(state: state, db: db, dune1: d1, dune2: d2, foundation: f, xfiles: x, shelfA: a, shelfB: b)
    }

    /// 検索欄に入れ、打ち終わり待ちが明けて一覧に反映されるまで待つ。
    private func type(_ query: String, into state: AppState) async throws {
        state.searchQuery = query
        try await waitUntil("search settled for \(query)") { state.searchDebounceTask == nil }
    }

    private func ids(_ state: AppState) -> Set<Int> { Set(state.displayedBooks.map(\.id)) }

    // MARK: - エラーの表示と、最後に通った検索語での引き直し

    @Test func aBrokenPatternShowsAnInlineErrorAndKeepsTheAcceptedResults() async throws {
        let fx = try makeFixture()
        try await type("/^Dune/", into: fx.state)
        #expect(fx.state.searchError == nil)
        #expect(fx.state.acceptedSearchQuery == "/^Dune/")
        #expect(ids(fx.state) == [fx.dune1, fx.dune2])

        try await type("/(ab/", into: fx.state)
        #expect(fx.state.searchError == SearchQueryError.invalidPattern("(ab").localizedMessage)
        #expect(fx.state.error == nil)   // アラートにしない
        #expect(fx.state.acceptedSearchQuery == "/^Dune/")
        #expect(ids(fx.state) == [fx.dune1, fx.dune2])

        // 直したら消える
        try await type("/^Found/", into: fx.state)
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.foundation])
    }

    @Test func aPatternBrokenFromTheStartFallsBackToTheWholeScope() async throws {
        let fx = try makeFixture()
        try await type("/(ab/", into: fx.state)
        #expect(fx.state.searchError != nil)
        #expect(fx.state.acceptedSearchQuery == "")
        #expect(ids(fx.state) == [fx.dune1, fx.dune2, fx.foundation, fx.xfiles])
    }

    @Test func switchingShelvesWithABrokenPatternUsesTheAcceptedQuery() async throws {
        let fx = try makeFixture()
        fx.state.switchTo(.shelf(id: fx.shelfA, name: "A", kind: .user))
        try await type("/^Dune/", into: fx.state)
        #expect(ids(fx.state) == [fx.dune1])
        try await type("/(ab/", into: fx.state)
        fx.state.switchTo(.shelf(id: fx.shelfB, name: "B", kind: .user))
        #expect(ids(fx.state) == [fx.dune2])   // 前の棚の本が残らない
        #expect(fx.state.searchError != nil)
        #expect(fx.state.error == nil)
    }

    @Test func deletingABookWithABrokenPatternRemovesItsRow() async throws {
        let fx = try makeFixture()
        try await type("/^Dune/", into: fx.state)
        try await type("/(ab/", into: fx.state)
        try fx.state.deleteBooksFromLibrary(bookIDs: [fx.dune1], undoManager: nil)
        #expect(ids(fx.state) == [fx.dune2])
        #expect(fx.state.searchError != nil)
    }

    /// 時間切れの語は、`refreshDisplayedBooks` が何度呼ばれても `searchQuery` が変わるまで試し直さない。
    /// 上限を 0 にして時間切れにし、上限を戻した後も一覧がその語で絞られないことで「送っていない」を見る。
    @Test func aTimedOutQueryIsNotRetriedUntilTheQueryChanges() async throws {
        let fx = try makeFixture()
        fx.db.regexSearchTimeLimit = 0
        #expect(throws: SearchQueryError.timedOut) {
            _ = try fx.db.searchBooks(query: "/^Dune/", sidebarScope: .library, allowsPathSearch: true)
        }
        try await type("/^Dune/", into: fx.state)
        #expect(fx.state.searchError == SearchQueryError.timedOut.localizedMessage)
        #expect(fx.state.acceptedSearchQuery == "")

        fx.db.regexSearchTimeLimit = 2.0
        for _ in 0..<3 { try fx.state.refreshDisplayedBooks() }
        #expect(fx.state.searchError == SearchQueryError.timedOut.localizedMessage)
        #expect(fx.state.acceptedSearchQuery == "")
        #expect(ids(fx.state).count == 4)   // 時間切れの語で引き直していない

        try await type("/^Dune/ ", into: fx.state)   // 語が変わったら試し直す
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.dune1, fx.dune2])
    }

    /// 受け付けた語での引き直しも失敗したら（データの変化で時間切れなど）、外へ投げずに "" で引く。
    @Test func whenTheAcceptedQueryAlsoFailsTheListFallsBackToEmptyQuery() async throws {
        let fx = try makeFixture()
        try await type("/^Dune/", into: fx.state)
        fx.db.regexSearchTimeLimit = 0
        try await type("/(ab/", into: fx.state)
        try fx.state.refreshDisplayedBooks()   // 本の編集などで呼ばれる
        #expect(fx.state.error == nil)
        #expect(fx.state.acceptedSearchQuery == "")
        #expect(ids(fx.state).count == 4)
        #expect(fx.state.searchError == SearchQueryError.invalidPattern("(ab").localizedMessage)
    }

    @Test func pathSearchIsAllowedLocally() async throws {
        let fx = try makeFixture()
        try await type("path:/xfiles/", into: fx.state)
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.xfiles])
    }

    // MARK: - 打ち終わり待ち

    @Test func plainQueriesApplyImmediately() throws {
        let fx = try makeFixture()
        let gate = SleepGate()
        fx.state.searchDebounceSleep = { await gate.sleep($0) }
        fx.state.searchQuery = "Foundation"
        #expect(fx.state.acceptedSearchQuery == "Foundation")
        #expect(ids(fx.state) == [fx.foundation])
        #expect(gate.durations.isEmpty)
        #expect(fx.state.searchDebounceTask == nil)
    }

    @Test func regexQueriesWaitForTheDebounce() async throws {
        let fx = try makeFixture()
        let gate = SleepGate()
        fx.state.searchDebounceSleep = { await gate.sleep($0) }
        let version = fx.state.booksDataVersion
        fx.state.searchQuery = "/D"
        fx.state.searchQuery = "/^Dune/"
        // 待ちの間は一覧も受け付けた語も変わらない
        #expect(fx.state.acceptedSearchQuery == "")
        #expect(ids(fx.state).count == 4)
        // 待ちの間に別の理由で引き直しても、打ちかけの語では引かない
        try fx.state.refreshDisplayedBooks()
        #expect(fx.state.acceptedSearchQuery == "")
        #expect(ids(fx.state).count == 4)
        try await waitUntil("both debounces started") { gate.durations.count == 2 }
        #expect(gate.durations.allSatisfy { $0 == .milliseconds(300) })

        gate.release()
        try await waitUntil("regex applied") { fx.state.acceptedSearchQuery == "/^Dune/" }
        #expect(ids(fx.state) == [fx.dune1, fx.dune2])
        // 追い越された "/D" は一覧に届かない（手での 1 回と、待ちが明けた 1 回だけ）
        #expect(fx.state.booksDataVersion == version + 2)
        #expect(fx.state.searchDebounceTask == nil)
    }

    @Test func changingFromRegexToPlainCancelsThePendingRegex() async throws {
        let fx = try makeFixture()
        let gate = SleepGate()
        fx.state.searchDebounceSleep = { await gate.sleep($0) }
        fx.state.searchQuery = "/^Dune/"
        let pending = try #require(fx.state.searchDebounceTask)
        fx.state.searchQuery = "Foundation"
        #expect(fx.state.searchDebounceTask == nil)
        #expect(fx.state.acceptedSearchQuery == "Foundation")
        try await waitUntil("debounce started") { gate.durations.count == 1 }
        let version = fx.state.booksDataVersion
        gate.release()
        await pending.value   // the cancelled task has run to its end
        #expect(fx.state.booksDataVersion == version)
        #expect(fx.state.acceptedSearchQuery == "Foundation")
        #expect(ids(fx.state) == [fx.foundation])
    }

    @Test func aPlainOrEmptyQueryClearsTheError() async throws {
        let fx = try makeFixture()
        try await type("/(ab/", into: fx.state)
        #expect(fx.state.searchError != nil)
        fx.state.searchQuery = "Foundation"
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.foundation])

        try await type("/(ab/", into: fx.state)
        #expect(fx.state.searchError != nil)
        fx.state.searchQuery = ""
        #expect(fx.state.searchError == nil)
        #expect(fx.state.acceptedSearchQuery == "")
        #expect(ids(fx.state).count == 4)
    }

    @Test func closingTheBundleResetsTheSearchState() async throws {
        let fx = try makeFixture()
        try await type("/^Dune/", into: fx.state)
        try await type("/(ab/", into: fx.state)
        #expect(fx.state.searchError != nil)
        fx.state.closeBundle()
        #expect(fx.state.searchError == nil)
        #expect(fx.state.acceptedSearchQuery == "")
        #expect(fx.state.searchDebounceTask == nil)
    }

    // MARK: - Browser pane（ファセット）

    @Test func facetsUseTheAcceptedQuery() async throws {
        let fx = try makeFixture()
        var patch = BookPatch()
        patch.author = "Herbert B"   // 棚 B の Dune だけ別の著者にして、棚を替えたことが値に出るようにする
        try fx.db.updateBook(id: fx.dune2, patch: patch)
        try await type("/^Dune/", into: fx.state)
        #expect(await fx.state.localFacetValues(columnSQL: "author", upperConstraints: []) == ["Herbert", "Herbert B"])
        try await type("/(ab/", into: fx.state)
        #expect(await fx.state.localFacetValues(columnSQL: "author", upperConstraints: []) == ["Herbert", "Herbert B"])
        #expect(fx.state.error == nil)
        // エラーの表示中に棚を替えても新しい棚の値になる（受け付けた "/^Dune/" で棚 B を引く）
        fx.state.switchTo(.shelf(id: fx.shelfB, name: "B", kind: .user))
        #expect(await fx.state.localFacetValues(columnSQL: "author", upperConstraints: []) == ["Herbert B"])
        fx.state.switchTo(.shelf(id: fx.shelfA, name: "A", kind: .user))
        #expect(await fx.state.localFacetValues(columnSQL: "author", upperConstraints: []) == ["Herbert"])
        try await type("Found", into: fx.state)
        #expect(await fx.state.localFacetValues(columnSQL: "author", upperConstraints: []) == ["Asimov"])
    }

    @Test func aRegexErrorInTheFacetQueryGivesNoValuesAndNoAlert() async throws {
        let fx = try makeFixture()
        fx.state.facetQuery = { _, _ in throw SearchQueryError.invalidPattern("(") }
        let values = await fx.state.localFacetValues(columnSQL: "author", upperConstraints: [])
        #expect(values.isEmpty)
        #expect(fx.state.error == nil)
    }

    @Test func theDefaultFacetQueryAllowsPathSearch() async throws {
        let fx = try makeFixture()
        try await type("path:/xfiles/", into: fx.state)
        #expect(await fx.state.localFacetValues(columnSQL: "author", upperConstraints: []) == ["Mulder"])
    }

    /// 鍵は受け付けた語を見る: 打ちかけの正規表現・壊れた正規表現では変わらない（列の数だけ重い検索が並ばない）。
    @Test func theFacetKeyDoesNotChangeWhileTypingOrOnAFailedRegex() async throws {
        let fx = try makeFixture()
        let settings = try #require(fx.state.librarySettings)
        try await type("/^Dune/", into: fx.state)
        let before = FacetRefreshKey.local(fx.state, settings: settings)
        let gate = SleepGate()
        fx.state.searchDebounceSleep = { await gate.sleep($0) }
        fx.state.searchQuery = "/(ab/"
        #expect(FacetRefreshKey.local(fx.state, settings: settings) == before)
        try await waitUntil("debounce started") { gate.durations.count == 1 }
        gate.release()
        try await waitUntil("settled") { fx.state.searchDebounceTask == nil }
        #expect(fx.state.searchError != nil)
        #expect(FacetRefreshKey.local(fx.state, settings: settings) == before)
    }

    // MARK: - 詳細ペインの値を検索欄へ

    @Test func jumpingWithASlashTitleEscapesIt() async throws {
        let fx = try makeFixture()
        let title = "/r/Dune (1).zip"
        try fx.db.updateBookTitle(id: fx.dune1, newTitle: title)
        fx.state.jumpToFilterOrSearch(field: .title, value: title)
        #expect(fx.state.searchQuery == #"title:/^\/r\/Dune \(1\)\.zip$/"#)
        try await waitUntil("settled") { fx.state.searchDebounceTask == nil }
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.dune1])
    }

    @Test func jumpingWithAFieldPrefixedMemoEscapesIt() async throws {
        let fx = try makeFixture()
        var patch = BookPatch()
        patch.memo = "http://example.com/a?b"
        try fx.db.updateBook(id: fx.foundation, patch: patch)
        fx.state.jumpToFilterOrSearch(field: .memo, value: "http://example.com/a?b")
        #expect(fx.state.searchQuery == #"memo:/http:\/\/example\.com\/a\?b/"#)
        try await waitUntil("settled") { fx.state.searchDebounceTask == nil }
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.foundation])
    }

    @Test func jumpingWithAVeryLongSlashTitleUsesAPrefixMatch() async throws {
        let fx = try makeFixture()
        let title = "/" + String(repeating: "a.", count: 200)   // エスケープ後は 256 を超える
        try fx.db.updateBookTitle(id: fx.xfiles, newTitle: title)
        fx.state.jumpToFilterOrSearch(field: .title, value: title)
        let q = fx.state.searchQuery
        #expect(q.hasPrefix(#"title:/^\/a\.a\."#))
        #expect(!q.hasSuffix("$/"))
        #expect(throws: Never.self) { _ = try RegexSearchQuery.parse(q) }
        try await waitUntil("settled") { fx.state.searchDebounceTask == nil }
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.xfiles])
    }

    @Test func jumpingWithAVeryLongFieldPrefixedMemoUsesAPrefixMatch() async throws {
        let fx = try makeFixture()
        let memo = "http://" + String(repeating: "a.", count: 200)   // エスケープ後は 256 を超える
        var patch = BookPatch()
        patch.memo = memo
        try fx.db.updateBook(id: fx.foundation, patch: patch)
        fx.state.jumpToFilterOrSearch(field: .memo, value: memo)
        let q = fx.state.searchQuery
        #expect(q.hasPrefix(#"memo:/^http:\/\/a\.a\."#))
        #expect(throws: Never.self) { _ = try RegexSearchQuery.parse(q) }
        try await waitUntil("settled") { fx.state.searchDebounceTask == nil }
        #expect(fx.state.searchError == nil)
        #expect(ids(fx.state) == [fx.foundation])
    }

    /// 列名の無い欄（volume）の値も、正規表現に読まれるならエスケープした列名なしの `/…/` にする。
    @Test func jumpingWithARegexLookingVolumeEscapesItWithoutAField() throws {
        #expect(AppState.searchText(forJumpTo: .volume, value: "/1") == #"/\/1/"#)
        #expect(AppState.searchText(forJumpTo: .volume, value: "v:/2") == #"/v:\/2/"#)
        #expect(throws: Never.self) { _ = try RegexSearchQuery.parse(#"/v:\/2/"#) }
        #expect(AppState.searchText(forJumpTo: .volume, value: "12") == "12")
        let long = "/" + String(repeating: "a.", count: 200)   // エスケープ後は 256 を超える
        let q = AppState.searchText(forJumpTo: .volume, value: long)
        #expect(q.hasPrefix(#"/^\/a\.a\."#))
        #expect(throws: Never.self) { _ = try RegexSearchQuery.parse(q) }
    }

    @Test func jumpingWithAPlainValueKeepsItAsIs() throws {
        let fx = try makeFixture()
        fx.state.jumpToFilterOrSearch(field: .title, value: "Dune")
        #expect(fx.state.searchQuery == "Dune")
    }
}
