// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryServerAPI
import RemoteClient
@testable import StackNest

/// G76 Task 6: リモートの一覧の `/books` だけに答える URLProtocol。
/// `q` が `failing` にあれば検索の 400（`{"error":{"message","code"}}`）、そうでなければ
/// 「どの q・scope で取ったか」を題名に書いた本を 1 冊返す。記録は URLSession のスレッドと main の両方から触るので `NSLock` で包む。
final class G76RemoteSearchStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedFailing: Set<String> = []
    nonisolated(unsafe) private static var storedQueries: [String] = []
    nonisolated(unsafe) private static var storedGate: DispatchSemaphore?
    nonisolated(unsafe) private static var storedGatedQuery: String?
    nonisolated(unsafe) private static var storedServerErrors: Set<String> = []
    nonisolated(unsafe) private static var storedTotalBooks = 1
    nonisolated(unsafe) private static var storedFailFromPage: [String: Int] = [:]
    nonisolated(unsafe) private static var storedFacetQueries: [String] = []
    nonisolated(unsafe) private static var storedMeGate: DispatchSemaphore?
    nonisolated(unsafe) private static var storedMeRequests = 0

    static var failing: Set<String> {
        get { lock.withLock { storedFailing } }
        set { lock.withLock { storedFailing = newValue } }
    }
    /// `/books` に来た q（q が無ければ ""）を来た順に。
    static var queries: [String] {
        get { lock.withLock { storedQueries } }
        set { lock.withLock { storedQueries = newValue } }
    }

    /// 非 nil の間、`/books` の応答をこの合図まで止める（応答の前の状態を見るため）。
    static var gate: DispatchSemaphore? {
        get { lock.withLock { storedGate } }
        set { lock.withLock { storedGate = newValue } }
    }

    /// 非 nil なら、その q の要求だけを `gate` で止める（nil なら全部）。
    static var gatedQuery: String? {
        get { lock.withLock { storedGatedQuery } }
        set { lock.withLock { storedGatedQuery = newValue } }
    }
    /// この q には 500 を返す（検索以外の失敗）。
    static var serverErrors: Set<String> {
        get { lock.withLock { storedServerErrors } }
        set { lock.withLock { storedServerErrors = newValue } }
    }

    /// 成功したときの本の総数（ページ・per で切り出して返す）。
    static var totalBooks: Int {
        get { lock.withLock { storedTotalBooks } }
        set { lock.withLock { storedTotalBooks = newValue } }
    }
    /// この q は、このページ以降で検索の 400（時間切れなど、後のページだけ失敗する形）。
    static var failFromPage: [String: Int] {
        get { lock.withLock { storedFailFromPage } }
        set { lock.withLock { storedFailFromPage = newValue } }
    }
    /// `/facets/…` に来た q（q が無ければ ""）。
    static var facetQueries: [String] {
        get { lock.withLock { storedFacetQueries } }
        set { lock.withLock { storedFacetQueries = newValue } }
    }

    /// 非 nil の間、`/me` の応答をこの合図まで止める。
    static var meGate: DispatchSemaphore? {
        get { lock.withLock { storedMeGate } }
        set { lock.withLock { storedMeGate = newValue } }
    }
    /// `/me` に来た要求の数。
    static var meRequests: Int {
        get { lock.withLock { storedMeRequests } }
        set { lock.withLock { storedMeRequests = newValue } }
    }

    static func message(for q: String) -> String { "壊れたパターン: \(q)" }

    /// 題名から「どの q・scope で取ったか」を読む形。
    static func title(q: String, scope: String, scopeId: String) -> String {
        "q=\(q)|scope=\(scope)|id=\(scopeId)"
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        var status = 200
        var body = Data("{}".utf8)
        var heldBy: DispatchSemaphore?
        if url.path.contains("/facets/") {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let q = items.first { $0.name == "q" }?.value ?? ""
            Self.lock.withLock { Self.storedFacetQueries.append(q) }
            body = Data("[]".utf8)
        } else if url.path.hasSuffix("/me") {
            heldBy = Self.meGate
            Self.lock.withLock { Self.storedMeRequests += 1 }
        } else if url.path.hasSuffix("/books") {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let value: (String) -> String = { name in items.first { $0.name == name }?.value ?? "" }
            let q = value("q")
            Self.lock.withLock { Self.storedQueries.append(q) }
            if let gate = Self.gate, Self.gatedQuery == nil || Self.gatedQuery == q { heldBy = gate }
            if Self.serverErrors.contains(q) {
                status = 500
            } else if Self.failing.contains(q)
                        || (Self.failFromPage[q].map { (Int(value("page")) ?? 1) >= $0 } ?? false) {
                status = 400
                body = try! JSONEncoder().encode(
                    SearchQueryErrorBody(message: Self.message(for: q), code: "invalid_pattern"))
            } else {
                let pageNo = Int(value("page")) ?? 1
                let per = Int(value("per")) ?? 100
                let total = Self.totalBooks
                let ids = Array(stride(from: (pageNo - 1) * per + 1, through: min(total, pageNo * per), by: 1))
                let books = ids.map { id in
                    BookListItemDTO(
                        id: id, title: Self.title(q: q, scope: value("scope"), scopeId: value("scopeId")),
                        author: nil, series: nil, volume: nil, rating: 0, unseen: true, bookType: 0, pages: 20,
                        lastPage: 0, lastReadAt: nil, dateAdded: Date(timeIntervalSince1970: 0), hasCover: false,
                        coverVersion: nil, filename: "a.zip")
                }
                let enc = JSONEncoder()
                enc.dateEncodingStrategy = .iso8601
                body = try! enc.encode(BookPageDTO(items: books, total: total, page: pageNo, perPage: per))
            }
        }
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        let respond = { [body] in
            self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        // 止める応答は別のキューで待つ（読み込みのスレッドを塞ぐと、同じ session の他の要求まで止まる）。
        if let heldBy {
            DispatchQueue.global().async { heldBy.wait(); respond() }
        } else {
            respond()
        }
    }
    override func stopLoading() {}
}

/// G76 Task 6: リモートの検索欄の正規表現のエラー。赤い帯（`errorText`）を出さず `searchError` に
/// サーバの文を出し、一覧は最後に通った検索語のまま（棚などを替えたらその棚で、最後に通った語で取り直す）。
@MainActor
@Suite("リモートの正規表現の検索のエラー", .serialized)
struct RemoteSearchQueryErrorTests {
    private func makeState(failing: Set<String> = []) -> RemoteLibraryState {
        G76RemoteSearchStub.failing = failing
        G76RemoteSearchStub.queries = []
        G76RemoteSearchStub.gate = nil
        G76RemoteSearchStub.gatedQuery = nil
        G76RemoteSearchStub.serverErrors = []
        G76RemoteSearchStub.totalBooks = 1
        G76RemoteSearchStub.failFromPage = [:]
        G76RemoteSearchStub.facetQueries = []
        G76RemoteSearchStub.meGate = nil
        G76RemoteSearchStub.meRequests = 0
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [G76RemoteSearchStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let s = RemoteLibraryState(
            client: client, serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)",
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: .temporary())
        return s
    }

    private func title(_ q: String, scope: String = "", id: String = "") -> String {
        G76RemoteSearchStub.title(q: q, scope: scope, scopeId: id)
    }

    /// stub に `/books` が `count` 回届くまで待つ（固定の sleep は使わない）。
    private func waitForRequests(_ count: Int) async {
        for _ in 0..<2000 where G76RemoteSearchStub.queries.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("壊れた正規表現: 一覧は前のまま・searchError にサーバの文・赤い帯なし")
    func brokenRegexKeepsListAndShowsInlineError() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/ab/"
        await s.reload()
        #expect(s.books.map(\.title) == [title("/ab/")])
        #expect(s.searchError == nil)
        #expect(s.acceptedSearchQuery == "/ab/")

        s.query = "/(/"
        await s.reload()
        #expect(s.books.map(\.title) == [title("/ab/")])
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
        #expect(s.errorText == nil)
        #expect(s.acceptedSearchQuery == "/ab/")
    }

    @Test("正規表現の検索は取りに行く前に一覧を空にしない（普通の語は今までどおり空にする）")
    func regexDoesNotClearBeforeFetching() async {
        let s = makeState()
        s.query = "abc"
        await s.reload()
        #expect(!s.books.isEmpty)

        s.query = "/de/"
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let pending = Task { await s.reload() }
        await waitForRequests(before + 1)
        // 要求がサーバに届いた時点（応答の前）でも一覧は前のまま。
        #expect(s.books.map(\.title) == [title("abc")])
        gate.signal()
        await pending.value
        #expect(s.books.map(\.title) == [title("/de/")])

        s.query = "plain"
        let before2 = G76RemoteSearchStub.queries.count
        let pending2 = Task { await s.reload() }
        await waitForRequests(before2 + 1)
        #expect(s.books.isEmpty)
        G76RemoteSearchStub.gate = nil
        gate.signal()
        await pending2.value
    }

    @Test("正規表現の検索は取れてから先頭へのスクロールを 1 回求める（最後に通った語へ戻ったときも）")
    func scrollResetAfterRegexFetch() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/ab/"
        let v0 = s.listScrollResetVersion
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let pending = Task { await s.reload() }
        await waitForRequests(1)
        // 取りに行った時点ではまだ求めない（一覧は前のまま）。
        #expect(s.listScrollResetVersion == v0)
        G76RemoteSearchStub.gate = nil
        gate.signal()
        await pending.value
        #expect(s.listScrollResetVersion == v0 + 1)

        // 壊れた語: page=1 から最後に通った語で取り直す（無限スクロールの窓が縮む）ので、先頭へ戻す。
        s.query = "/(/"
        await s.reload()
        #expect(s.listScrollResetVersion == v0 + 2)
        // 位置を保つ取り直し（clearFirst: false）は求めない。
        s.query = "/cd/"
        await s.reload(clearFirst: false)
        #expect(s.listScrollResetVersion == v0 + 2)
    }

    @Test("正規表現のまま棚を替えて取れなかったら一覧を空にする（前の棚の本を残さない）")
    func failedShelfSwitchWithRegexClearsTheList() async {
        let s = makeState()
        s.query = "/ab/"
        await s.reload()
        #expect(!s.books.isEmpty)
        G76RemoteSearchStub.serverErrors = ["/ab/"]
        s.sidebarSelection = .shelf(5)
        await s.reload()
        #expect(s.books.isEmpty)
        #expect(s.errorText != nil)
        #expect(s.searchError == nil)
    }

    @Test("古い取得の応答は今の検索のエラーを消さず、通った語も戻さない")
    func staleResponseDoesNotTouchTheSearchState() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/ab/"
        await s.reload()
        // /cd/ の取得を止めておき、その間に壊れた語を打つ。
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gatedQuery = "/cd/"
        G76RemoteSearchStub.gate = gate
        s.query = "/cd/"
        let stale = Task { await s.reload() }
        await waitForRequests(2)
        s.query = "/(/"
        await s.reload()
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
        #expect(s.acceptedSearchQuery == "/ab/")
        // 古い /cd/ が今ごろ通っても、今のエラー・通った語は変わらない。
        G76RemoteSearchStub.gate = nil
        gate.signal()
        await stale.value
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
        #expect(s.acceptedSearchQuery == "/ab/")
        // 一覧も今の語（/ab/ に戻した一覧）のまま。古い /cd/ の本で置き換えない。
        #expect(s.books.map(\.title) == [title("/ab/")])
        #expect(s.total == 1)
    }

    @Test("ページ送りの古い応答も一覧を置き換えない")
    func staleLoadDoesNotReplaceTheList() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/ab/"
        await s.reload()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gatedQuery = "/cd/"
        G76RemoteSearchStub.gate = gate
        s.query = "/cd/"
        let stale = Task { await s.load() }
        await waitForRequests(2)
        s.query = "/(/"
        await s.reload()
        #expect(s.books.map(\.title) == [title("/ab/")])
        G76RemoteSearchStub.gate = nil
        gate.signal()
        await stale.value
        #expect(s.books.map(\.title) == [title("/ab/")])
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
    }

    @Test("正規表現の検索がライブ同期に追い越されても、先頭へのスクロールは求める")
    func regexReloadOvertakenByLiveReloadStillResetsScroll() async {
        let s = makeState()
        s.query = "/ab/"
        await s.reload()
        let v0 = s.listScrollResetVersion
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        s.query = "/cd/"
        let overtaken = Task { await s.reload() }
        await waitForRequests(2)
        // ライブ同期の取り直しは止めずに先に終わらせる。
        G76RemoteSearchStub.gate = nil
        await s.liveReload()
        #expect(s.books.map(\.title) == [title("/cd/")])
        gate.signal()
        await overtaken.value
        #expect(s.books.map(\.title) == [title("/cd/")])
        #expect(s.listScrollResetVersion == v0 + 1)
    }

    @Test("正規表現の検索が利用者の新しい読み込みに追い越されたら、遅れた応答で先頭へ飛ばさない")
    func regexReloadOvertakenByNewerReloadDoesNotResetScroll() async {
        let s = makeState()
        s.query = "/ab/"
        await s.reload()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        s.query = "/cd/"
        let overtaken = Task { await s.reload() }
        await waitForRequests(2)
        // 利用者が打ち直し、新しい読み込みが先に届く（ここで先頭へ 1 回）。
        G76RemoteSearchStub.gate = nil
        s.query = "/ef/"
        await s.reload()
        let v = s.listScrollResetVersion
        gate.signal()
        await overtaken.value
        #expect(s.books.map(\.title) == [title("/ef/")])
        #expect(s.listScrollResetVersion == v)
    }

    @Test("正規表現の検索がページ送りに追い越されても、遅れた応答で先頭へ飛ばさない")
    func regexReloadOvertakenByLoadDoesNotResetScroll() async {
        let s = makeState()
        s.query = "/ab/"
        await s.reload()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        s.query = "/cd/"
        let overtaken = Task { await s.reload() }
        await waitForRequests(2)
        G76RemoteSearchStub.gate = nil
        await s.load()
        let v = s.listScrollResetVersion
        gate.signal()
        await overtaken.value
        #expect(s.listScrollResetVersion == v)
    }

    @Test("古い取得の失敗は今の一覧を空にせず、赤い帯も出さない")
    func staleFailureDoesNotClearTheList() async {
        let s = makeState()
        s.query = "/ab/"
        await s.reload()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gatedQuery = "/cd/"
        G76RemoteSearchStub.gate = gate
        G76RemoteSearchStub.serverErrors = ["/cd/"]
        s.query = "/cd/"
        let stale = Task { await s.reload() }
        await waitForRequests(2)
        s.query = "/ef/"
        await s.reload()
        #expect(s.books.map(\.title) == [title("/ef/")])
        G76RemoteSearchStub.gate = nil
        gate.signal()
        await stale.value
        #expect(s.books.map(\.title) == [title("/ef/")])
        #expect(s.errorText == nil)
    }

    @Test("エラーの表示中に棚を替えると、その棚を最後に通った検索語で取る（壊れた語は送り直さない）")
    func shelfSwitchWhileErrorUsesAcceptedQuery() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/ab/"
        await s.reload()
        s.query = "/(/"
        await s.reload()
        let sent = G76RemoteSearchStub.queries.count

        s.sidebarSelection = .shelf(5)
        await s.reload()
        #expect(s.books.map(\.title) == [title("/ab/", scope: "shelf", id: "5")])
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
        #expect(s.errorText == nil)
        // 壊れた語は送り直していない（最後に通った語だけ）。
        #expect(Array(G76RemoteSearchStub.queries.dropFirst(sent)) == ["/ab/"])
    }

    @Test("最後に通った語も失敗したら空の検索で取る")
    func fallsBackToEmptyWhenAcceptedAlsoFails() async {
        let s = makeState()
        s.query = "/ab/"
        await s.reload()
        G76RemoteSearchStub.failing = ["/(/", "/ab/"]
        s.query = "/(/"
        await s.reload()
        #expect(s.books.map(\.title) == [title("")])
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
        #expect(s.errorText == nil)
        #expect(s.acceptedSearchQuery == "")
    }

    @Test("最初から壊れている語は空の検索で取る")
    func brokenFromTheStartFallsBackToEmpty() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/(/"
        await s.reload()
        #expect(s.books.map(\.title) == [title("")])
        #expect(s.searchError != nil)
        #expect(s.errorText == nil)
        #expect(G76RemoteSearchStub.queries == ["/(/", ""])
    }

    @Test("検索欄が変わるまで失敗した語を送り直さない・変われば送り直す")
    func failedQueryIsNotRetriedUntilTheTextChanges() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/(/"
        await s.reload()
        await s.reload()
        #expect(G76RemoteSearchStub.queries == ["/(/", "", ""])

        s.query = "/(/x"
        s.query = "/(/"
        await s.reload()
        #expect(G76RemoteSearchStub.queries.suffix(2) == ["/(/", ""])
    }

    @Test("直した語が通ると searchError が消える（普通の語・空でも）")
    func fixedQueryClearsTheError() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/(/"
        await s.reload()
        #expect(s.searchError != nil)
        s.query = "/(a)/"
        await s.reload()
        #expect(s.searchError == nil)
        #expect(s.books.map(\.title) == [title("/(a)/")])

        s.query = "/(/"
        await s.reload()
        #expect(s.searchError != nil)
        s.query = ""
        await s.reload()
        #expect(s.searchError == nil)
    }

    @Test("liveReload（ページ表示・無限スクロール）でも検索の 400 で赤い帯を出さない", arguments: [
        RemoteScrollMode.paged, .infinite,
    ])
    func liveReloadDoesNotShowTheRedBanner(mode: RemoteScrollMode) async {
        let s = makeState(failing: ["/(/"])
        s.scrollMode = mode
        s.query = "/ab/"
        await s.reload()
        s.query = "/(/"
        await s.liveReload()
        #expect(s.errorText == nil)
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
        #expect(s.books.map(\.title) == [title("/ab/")])
    }

    @Test("load（ページ送り）でも検索の 400 で赤い帯を出さない")
    func loadDoesNotShowTheRedBanner() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/ab/"
        await s.reload()
        s.query = "/(/"
        await s.load()
        #expect(s.errorText == nil)
        #expect(s.searchError != nil)
        #expect(s.books.map(\.title) == [title("/ab/")])
    }

    @Test("presentRemoteError に検索の 400 が来ても赤い帯ではなく searchError")
    func presentRemoteErrorRoutesSearchQueryInline() {
        let s = makeState()
        s.presentRemoteError(.searchQuery(code: "invalid_pattern", message: "文"))
        #expect(s.errorText == nil)
        #expect(s.searchError == "文")
    }

    // MARK: - 2 ページ目以降の失敗（fix round 1）

    /// 無限スクロールで 250 冊のうち 1 チャンク目（100 冊）を `/ab/` で取った状態。
    private func infiniteStateWithFirstChunk(failing: Set<String> = []) async -> RemoteLibraryState {
        let s = makeState(failing: failing)
        G76RemoteSearchStub.totalBooks = 250
        s.scrollMode = .infinite
        s.query = "/ab/"
        await s.reload()
        return s
    }

    @Test("loadMore の 2 ページ目で検索の 400 → 絞っていない本を継ぎ足さず、1 ページ目から 1 つの語で取り直す")
    func loadMoreFailureRestartsFromTheFirstPage() async {
        let s = await infiniteStateWithFirstChunk()
        #expect(s.books.count == 100)
        G76RemoteSearchStub.failFromPage = ["/ab/": 2]
        let v = s.listScrollResetVersion
        await s.loadMore()
        #expect(Set(s.books.map(\.title)) == [title("")])
        #expect(s.books.count == 100)
        #expect(s.page == 1)
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/ab/"))
        #expect(s.errorText == nil)
        #expect(s.acceptedSearchQuery == "")
        #expect(s.listScrollResetVersion == v + 1)
    }

    @Test("エラーの表示中の loadMore は、最後に通った語で続きを取る（混ざらない）")
    func loadMoreWhileErrorUsesTheAcceptedQuery() async {
        let s = await infiniteStateWithFirstChunk(failing: ["/(/"])
        s.query = "/(/"
        await s.reload()
        await s.loadMore()
        #expect(s.books.count == 200)
        #expect(Set(s.books.map(\.title)) == [title("/ab/")])
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
    }

    @Test("無限スクロールの liveReload で後のページが検索の 400 → 1 つの語の 1 ページ目に揃える")
    func infiniteLiveReloadFailureOnALaterPageDoesNotMix() async {
        let s = await infiniteStateWithFirstChunk()
        await s.loadMore()
        await s.loadMore()
        #expect(s.books.count == 250)
        G76RemoteSearchStub.failFromPage = ["/ab/": 2]
        await s.liveReload()
        #expect(Set(s.books.map(\.title)) == [title("")])
        #expect(s.books.count == 100)
        #expect(s.page == 1)
        #expect(s.errorText == nil)
        #expect(s.searchError != nil)
    }

    @Test("無限スクロールの liveReload は 1 ページ目で語を決めてから残りを同じ語で取る")
    func infiniteLiveReloadSettlesTheFirstPageFirst() async {
        let s = await infiniteStateWithFirstChunk(failing: ["/(/"])
        await s.loadMore()
        #expect(s.books.count == 200)
        s.query = "/(/"
        await s.liveReload()
        #expect(s.books.count == 200)
        #expect(Set(s.books.map(\.title)) == [title("/ab/")])
        #expect(s.errorText == nil)
        #expect(s.searchError == G76RemoteSearchStub.message(for: "/(/"))
    }

    @Test("ページ表示の load（2 ページ目）で検索の 400 → 絞っていない 2 ページ目ではなく 1 ページ目から")
    func pagedLoadFailureRestartsFromTheFirstPage() async {
        let s = makeState()
        G76RemoteSearchStub.totalBooks = 250
        s.scrollMode = .paged
        s.per = 100
        s.query = "/ab/"
        await s.reload()
        G76RemoteSearchStub.failFromPage = ["/ab/": 2]
        s.page = 2
        await s.load()
        #expect(s.page == 1)
        #expect(Set(s.books.map(\.title)) == [title("")])
        #expect(s.books.first?.id == 1)
        #expect(s.errorText == nil)
        #expect(s.searchError != nil)
    }

    // MARK: - 取り直しの間の続きの読み込み（G86）

    @Test("正規表現の検索の取り直しの間は続きを読まない（2 ページ目が抜けない）")
    func loadingMoreWaitsForARegexReload() async {
        let s = await infiniteStateWithFirstChunk()
        #expect(s.books.map(\.id) == Array(1...100))

        s.query = "/cd/"
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let pending = Task { await s.reload() }
        await waitForRequests(before + 1)
        // 止めるのは取り直しの 1 ページ目だけ。続きの要求が出れば、先に答えが返る。
        G76RemoteSearchStub.gate = nil
        await s.loadMore()
        // 残してある前の一覧に、新しい検索の続きを継ぎ足さない。
        #expect(s.books.map(\.title) == Array(repeating: title("/ab/"), count: 100))
        gate.signal()
        await pending.value

        await s.loadMore()
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...250))
        #expect(Set(s.books.map(\.title)) == [title("/cd/")])
    }

    @Test("取り直しが 500 で終わった後も、やり直せば続きを読める")
    func loadingMoreWorksAfterAFailedReload() async {
        let s = await infiniteStateWithFirstChunk()
        G76RemoteSearchStub.serverErrors = ["/cd/"]
        s.query = "/cd/"
        await s.reload()
        #expect(s.books.isEmpty)
        #expect(s.errorText != nil)

        G76RemoteSearchStub.serverErrors = []
        await s.reload()
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
    }

    @Test("取り直しが失敗して一覧が空になったら、続きを読まない（先頭のページが抜けた一覧にしない）",
          arguments: ["/新/", "新"])
    func loadingMoreAfterAFailedReloadDoesNotSkipTheFirstPage(_ query: String) async {
        let s = await infiniteStateWithFirstChunk()
        G76RemoteSearchStub.serverErrors = [query]
        s.query = query
        await s.reload()
        #expect(s.books.isEmpty)
        let shown = s.errorText
        #expect(shown != nil)

        G76RemoteSearchStub.serverErrors = []   // 失敗は一時的で、次の要求は通る
        let before = G76RemoteSearchStub.queries.count
        await s.loadMore()
        #expect(s.books.isEmpty)
        #expect(s.errorText == shown)
        #expect(G76RemoteSearchStub.queries.count == before)

        await s.reload()
        #expect(s.books.count == 100 && s.page == 1 && s.errorText == nil)
    }

    @Test("取り直しが取り消された後も、やり直せば続きを読める")
    func loadingMoreWorksAfterACancelledReload() async {
        let s = await infiniteStateWithFirstChunk()
        s.query = "/cd/"
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let pending = Task { await s.reload() }
        await waitForRequests(before + 1)
        pending.cancel()
        await pending.value
        G76RemoteSearchStub.gate = nil
        gate.signal()
        // 取り消しは失敗として扱わない（一覧は前のまま・赤い帯なし）。
        #expect(s.books.map(\.title) == Array(repeating: title("/ab/"), count: 100))
        #expect(s.errorText == nil)

        await s.reload()
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(Set(s.books.map(\.title)) == [title("/cd/")])
    }

    @Test("続きの読み込みは、取り直しの後ろの /me を待たない")
    func loadingMoreDoesNotWaitForTheTierCheck() async {
        let s = makeState()
        G76RemoteSearchStub.totalBooks = 250
        s.scrollMode = .infinite
        s.query = "/ab/"
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.meGate = gate
        let pending = Task { await s.reload() }
        for _ in 0..<2000 where G76RemoteSearchStub.meRequests < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(G76RemoteSearchStub.meRequests == 1)
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        G76RemoteSearchStub.meGate = nil
        gate.signal()
        await pending.value
        #expect(s.books.map(\.id) == Array(1...200))
    }

    @Test("追い越された古い取り直しが返らなくても、新しい一覧の続きを読める")
    func anOvertakenReloadDoesNotBlockLoadingMore() async {
        let s = await infiniteStateWithFirstChunk()
        s.query = "/cd/"
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let overtaken = Task { await s.reload() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        s.query = "/ef/"
        await s.reload()
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.page == 2)
        gate.signal()
        await overtaken.value
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(Set(s.books.map(\.title)) == [title("/ef/")])
        #expect(s.page == 2)
    }

    @Test("古い取り直しが先に返っても、新しい取り直しを待つ間は続きを読まない")
    func anOlderReloadReturningFirstKeepsLoadingMoreStopped() async {
        let s = await infiniteStateWithFirstChunk()
        let older = await heldReload(s, query: "/cd/"), newer = await heldReload(s, query: "/ef/")
        older.gate.signal()
        await older.task.value
        let before = G76RemoteSearchStub.queries.count
        await s.loadMore()
        #expect(G76RemoteSearchStub.queries.count == before)
        #expect(s.books.map(\.title) == Array(repeating: title("/ab/"), count: 100))
        newer.gate.signal()
        await newer.task.value
        #expect(s.books.map(\.id) == Array(1...100))
        #expect(Set(s.books.map(\.title)) == [title("/ef/")])
        #expect(s.page == 1)
    }

    /// 1 ページ目の応答だけを止めた取り直しを始める。
    private func heldReload(_ s: RemoteLibraryState, query: String? = nil, clearFirst: Bool = true) async
        -> (task: Task<Void, Never>, gate: DispatchSemaphore) {
        if let query { s.query = query }
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let task = Task { await s.reload(clearFirst: clearFirst) }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        return (task, gate)
    }

    @Test("位置を保つ取り直しが重なっても、断った続きの読み込みは失われない")
    func aRefusedLoadMoreSurvivesAnotherReloadThatKeepsTheList() async {
        let s = await infiniteStateWithFirstChunk()
        let older = await heldReload(s, clearFirst: false)
        await s.loadMore()
        #expect(s.books.count == 100)
        let newer = await heldReload(s, clearFirst: false)
        newer.gate.signal()
        await newer.task.value
        for _ in 0..<400 where s.books.count < 200 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(s.books.map(\.id) == Array(1...200))
        older.gate.signal()
        await older.task.value
        #expect(s.books.map(\.id) == Array(1...200))
    }

    @Test("正規表現の取り直しの間に断った続きは、次の位置を保つ取り直しに持ち越さない")
    func aRefusalDuringARegexReloadIsNotCarriedOver() async {
        let s = await infiniteStateWithFirstChunk()
        let regex = await heldReload(s, query: "/cd/")
        await s.loadMore()
        regex.gate.signal()
        await regex.task.value
        let before = G76RemoteSearchStub.queries.count
        await s.reload(clearFirst: false)
        // 自動の読み込みが始まっていれば、これは断られるか 3 ページ目を取るので、200 冊にならない。
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(G76RemoteSearchStub.queries.count == before + 2)
    }

    @Test("一覧を残す取り直しの間に断った続きの読み込みは、取れた後に 1 回だけ自動で始まる")
    func aRefusedLoadMoreRunsAfterAReloadThatKeepsTheList() async {
        let s = await infiniteStateWithFirstChunk()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let pending = Task { await s.reload(clearFirst: false) }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        await s.loadMore()
        #expect(s.books.count == 100)
        #expect(G76RemoteSearchStub.queries.count == before + 1)
        gate.signal()
        await pending.value
        for _ in 0..<400 where s.books.count < 200 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.page == 2)
        #expect(G76RemoteSearchStub.queries.count == before + 2)
    }

    @Test("続きの読み込みがライブ同期に追い越されても、続きは一覧に入る")
    func loadingMoreSurvivesALiveReloadThatOvertakesIt() async {
        let s = await infiniteStateWithFirstChunk()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let more = Task { await s.loadMore() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        await s.liveReload()
        gate.signal()
        await more.value
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.page == 2)
    }

    @Test("ライブ同期の間に入った続きが、同期の結果で消えたままにならない")
    func aChunkLoadedDuringALiveReloadComesBack() async {
        let s = await infiniteStateWithFirstChunk()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let live = Task { await s.liveReload() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        await s.loadMore()
        #expect(s.books.count == 200)
        gate.signal()
        await live.value
        for _ in 0..<400 where s.books.count < 200 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.page == 2)
    }

    @Test("続きの読み込みが利用者の新しい検索に追い越されたら、古い続きは足さない")
    func loadingMoreOvertakenByANewSearchIsDropped() async {
        let s = await infiniteStateWithFirstChunk()
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let more = Task { await s.loadMore() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        s.query = "/cd/"
        await s.reload()
        gate.signal()
        await more.value
        #expect(s.books.map(\.id) == Array(1...100))
        #expect(Set(s.books.map(\.title)) == [title("/cd/")])
        #expect(G76RemoteSearchStub.queries.count == before + 2)
    }

    /// 応答だけを止めた続きの読み込みを始める。
    private func heldLoadMore(_ s: RemoteLibraryState) async -> (task: Task<Void, Never>, gate: DispatchSemaphore) {
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let task = Task { await s.loadMore() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        return (task, gate)
    }

    private func waitForBooks(_ s: RemoteLibraryState, _ count: Int) async {
        for _ in 0..<400 where s.books.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("ライブ同期の間に続きが 2 回走っても、途中のページが抜けない")
    func twoChunksDuringALiveReloadLeaveNoGap() async {
        let s = await infiniteStateWithFirstChunk()
        let liveGate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = liveGate
        let before = G76RemoteSearchStub.queries.count
        let live = Task { await s.liveReload() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        await s.loadMore()
        #expect(s.books.count == 200)
        let third = await heldLoadMore(s)
        liveGate.signal()
        await live.value
        third.gate.signal()
        await third.task.value
        await waitForBooks(s, 200)
        #expect(s.books.count >= 200)
        #expect(s.books.map(\.id) == Array(1...s.books.count))
    }

    @Test("前の検索の続きが返っていなくても、新しい検索の続きを読める")
    func anOldChunkInFlightDoesNotBlockTheNewSearch() async {
        let s = await infiniteStateWithFirstChunk()
        let old = await heldLoadMore(s)
        s.query = "/cd/"
        await s.reload()
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        old.gate.signal()
        await old.task.value
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(Set(s.books.map(\.title)) == [title("/cd/")])
    }

    @Test("続きの読み込みが、一覧を残す取り直しに追い越されても、続きは一覧に入る")
    func loadingMoreSurvivesAReloadThatKeepsTheList() async {
        let s = await infiniteStateWithFirstChunk()
        let old = await heldLoadMore(s)
        await s.reload(clearFirst: false)
        await waitForBooks(s, 200)
        #expect(s.books.map(\.id) == Array(1...200))
        old.gate.signal()
        await old.task.value
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.page == 2)
    }

    @Test("先に空にする取り直しの後は、断った続きの読み込みを自動で始めない")
    func aReloadThatClearsTheListDoesNotLoadTheSecondPage() async {
        let s = await infiniteStateWithFirstChunk()
        s.query = "plain"
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let pending = Task { await s.reload() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        await s.loadMore()
        gate.signal()
        await pending.value
        #expect(s.books.map(\.id) == Array(1...100))
        #expect(G76RemoteSearchStub.queries.count == before + 1)
        // 自動の読み込みが始まっていれば、これは断られるか 3 ページ目を取るので、200 冊にならない。
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(G76RemoteSearchStub.queries.count == before + 2)
    }

    /// ページ表示（500 冊・100 冊ずつ）の 3 ページ目で `/cd/` の検索を始め、1 ページ目の応答だけを止めた状態。
    private func pagedStateDuringARegexReload() async -> (RemoteLibraryState, Task<Void, Never>, DispatchSemaphore) {
        let s = makeState()
        G76RemoteSearchStub.totalBooks = 500
        s.scrollMode = .paged
        s.per = 100
        s.query = "/ab/"
        await s.reload()
        s.page = 3
        await s.load()
        #expect(s.books.first?.id == 201)
        s.query = "/cd/"
        let gate = DispatchSemaphore(value: 0)
        G76RemoteSearchStub.gate = gate
        let before = G76RemoteSearchStub.queries.count
        let pending = Task { await s.reload() }
        await waitForRequests(before + 1)
        G76RemoteSearchStub.gate = nil
        return (s, pending, gate)
    }

    @Test("ページ表示: 正規表現の検索がライブ同期に追い越されても、新しい検索の 1 ページ目を出す")
    func aLiveRefreshDuringARegexReloadShowsTheFirstPage() async {
        let (s, pending, gate) = await pagedStateDuringARegexReload()
        await s.liveReload()
        gate.signal()
        await pending.value
        #expect(s.page == 1)
        #expect(s.books.map(\.id) == Array(1...100))
        #expect(Set(s.books.map(\.title)) == [title("/cd/")])
    }

    @Test("ページ表示: 正規表現の検索の取り直しの間に「次へ」を押すと、新しい検索の 2 ページ目になる")
    func nextPageDuringARegexReloadGoesToPageTwo() async {
        let (s, pending, gate) = await pagedStateDuringARegexReload()
        // ページャの「次へ」と同じ操作。
        s.page += 1
        await s.load()
        gate.signal()
        await pending.value
        #expect(s.page == 2)
        #expect(s.books.map(\.id) == Array(101...200))
        #expect(Set(s.books.map(\.title)) == [title("/cd/")])
    }

    // MARK: - ブラウザ区画・ジャンプ（fix round 1）

    @Test("ブラウザ区画も最後に通った検索語で読む（鍵も打ちかけ・失敗で変わらない）")
    func facetsUseTheAcceptedQuery() async {
        let s = makeState(failing: ["/(/"])
        s.query = "/ab/"
        await s.reload()
        let key = s.facetRefreshKey
        s.query = "/(/"
        #expect(s.facetRefreshKey == key)
        await s.reload()
        #expect(s.facetRefreshKey == key)
        _ = await s.facetValues("author", [])
        #expect(G76RemoteSearchStub.facetQueries == ["/ab/"])
        s.query = "/cd/"
        await s.reload()
        #expect(s.facetRefreshKey != key)
        _ = await s.facetValues("author", [])
        #expect(G76RemoteSearchStub.facetQueries.last == "/cd/")
    }

    @Test("詳細ペインのジャンプ: / や http:// で始まる題名・メモは、その値に当たる正規表現にして検索する")
    func jumpEscapesRegexLookingValues() async {
        let s = makeState()
        await s.jumpToFilter(field: .memo, value: "http://a.example/x")
        #expect(s.query == AppState.searchText(forJumpTo: .memo, value: "http://a.example/x"))
        #expect(s.query.hasPrefix("memo:/"))
        #expect(s.searchError == nil)
        await s.jumpToFilter(field: .title, value: "/最初")
        #expect(s.query.hasPrefix("title:/^"))
        await s.jumpToFilter(field: .memo, value: "ふつうのメモ")
        #expect(s.query == "ふつうのメモ")
    }
}
