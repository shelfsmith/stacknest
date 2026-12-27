// SPDX-License-Identifier: MIT
import Testing
import AppKit
import AppCore
import LibraryServerAPI
import LibraryStore
import RemoteClient
@testable import StackNest

/// 500 冊の書庫のふりをする URLProtocol。`/books` に来た page と fields を記録し、ほかの操作は成功で返す。
private final class ListRefreshStub: URLProtocol, @unchecked Sendable {
    struct Request: Equatable {
        let page: Int
        let fields: String
        var query = ""
    }
    enum Failure { case busy, server }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedRequests: [Request] = []
    nonisolated(unsafe) private static var storedNext: [Failure] = []
    nonisolated(unsafe) private static var storedBusyPage: Int?
    nonisolated(unsafe) private static var storedGate: DispatchSemaphore?
    nonisolated(unsafe) private static var storedMe: Data?

    static var requests: [Request] { lock.withLock { storedRequests } }
    /// 次からの `/books` を、この順に 1 回ずつ失敗させる。
    static func failNext(_ failures: [Failure]) { lock.withLock { storedNext = failures } }
    /// 次に来るこのページの `/books` を、1 回だけ混雑で断る。
    static func refuseOnce(page: Int) { lock.withLock { storedBusyPage = page } }
    /// 非 nil の間に来た `/books` の応答を、この合図まで止める。
    static func hold(_ gate: DispatchSemaphore?) { lock.withLock { storedGate = gate } }
    /// `/me` の応答。nil の間は 404 を返す。
    static func answerMe(_ reply: MeReply) { lock.withLock { storedMe = encoded(reply) } }
    static func reset() {
        lock.withLock {
            storedRequests = []
            storedNext = []
            storedBusyPage = nil
            storedGate = nil
            storedMe = nil
        }
    }

    private static func encoded(_ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try! encoder.encode(value)
    }

    private static func page(_ page: Int, per: Int) -> Data {
        let ids = Array(stride(from: (page - 1) * per + 1, through: min(500, page * per), by: 1))
        let items = ids.map { id in
            BookListItemDTO(
                id: id, title: "本 \(id)", author: nil, series: nil, volume: nil, rating: 0, unseen: true,
                bookType: 0, pages: 20, lastPage: 0, lastReadAt: nil, dateAdded: Date(timeIntervalSince1970: 0),
                hasCover: false, coverVersion: nil, filename: "a.zip")
        }
        return encoded(BookPageDTO(items: items, total: 500, page: page, perPage: per))
    }

    private static let detail = encoded(BookDetailDTO(
        id: 1, title: "本 1", author: nil, genre: nil, path: nil, dateAdded: Date(timeIntervalSince1970: 0),
        playDate: nil, bookType: 0, fileType: 0, pages: 20, rating: 0, unseen: true, keywordA: nil, keywordB: nil,
        keywordC: nil, neta: nil, memo: nil, series: nil, volume: nil, coverImageName: nil, coverCropRectJSON: nil,
        pageDirection: nil))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        var status = 200
        var headers = ["Content-Type": "application/json"]
        var body = Data("{}".utf8)
        var heldBy: DispatchSemaphore?
        if url.path.hasSuffix("/books"), request.httpMethod == "GET" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let value: (String) -> String? = { name in items.first { $0.name == name }?.value }
            let pageNo = Int(value("page") ?? "") ?? 1
            let failure: Failure? = Self.lock.withLock {
                Self.storedRequests.append(Request(page: pageNo, fields: value("fields") ?? "", query: value("q") ?? ""))
                heldBy = Self.storedGate
                if Self.storedBusyPage == pageNo {
                    Self.storedBusyPage = nil
                    return .busy
                }
                return Self.storedNext.isEmpty ? nil : Self.storedNext.removeFirst()
            }
            switch failure {
            case .busy:
                status = 503
                headers["Retry-After"] = "1"
                body = Self.encoded(SearchQueryErrorBody(message: "busy", code: RequestLimitCode.busy.rawValue))
            case .server:
                status = 500
            case nil:
                body = Self.page(pageNo, per: Int(value("per") ?? "") ?? 100)
            }
        } else if url.path.hasSuffix("/books/stamp") {
            body = Data(#"{"updated":1}"#.utf8)
        } else if url.path.contains("/books/") {
            body = Self.detail
        } else if url.path.hasSuffix("/me") {
            if let me = Self.lock.withLock({ Self.storedMe }) { body = me } else { status = 404 }
        }
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        let respond = { [body] in
            self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if let heldBy {
            DispatchQueue.global().async { heldBy.wait(); respond() }
        } else {
            respond()
        }
    }
    override func stopLoading() {}
}

/// 本の操作の後と、表示する列が増えたときの取り直しが、読み込んだ範囲を保つこと。
@MainActor
@Suite("リモートの一覧の取り直し", .serialized)
final class RemoteListRefreshTests {
    /// 一覧の状態は使い捨ての領域に書く（アプリの設定の領域に残さない）。
    private let prefs = TemporaryDefaults("RemoteListRefresh")

    deinit { prefs.remove() }

    enum Edit: CaseIterable {
        case rating, unseen, stamp, shelf, cover, regenerateCover, externalCover
    }

    private func makeState(_ mode: RemoteScrollMode) -> RemoteLibraryState {
        ListRefreshStub.reset()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ListRefreshStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let s = RemoteLibraryState(
            client: client, serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)",
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: RemoteBrowsePreferences(defaults: prefs.defaults))
        s.scrollMode = mode
        s.per = 100
        s.busyRetrySleep = { _ in }
        return s
    }

    /// 無限スクロールで 200 冊まで読んだ状態。
    private func twoChunks() async -> RemoteLibraryState {
        let s = makeState(.infinite)
        await s.reload()
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        return s
    }

    private func perform(_ edit: Edit, on s: RemoteLibraryState) async throws {
        s.tier = .edit
        s.multiSelection = [1]
        switch edit {
        case .rating: s.setRating(ids: [1], 3)
        case .unseen: s.setUnseen(ids: [1], false)
        case .stamp: s.applyStamp(field: .genre, value: "A")
        case .shelf: await s.removeSelectionFromShelf(9, ids: [1])
        case .cover:
            try await s.setRemoteCover(bookID: 1, coverImageName: "1.jpg", setName: true, cropJSON: nil, setCrop: false)
        case .regenerateCover: await s.regenerateCover(bookID: 1)
        case .externalCover:
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let png = try #require(rep.representation(using: .png, properties: [:]))
            await s.setRemoteExternalCover(bookID: 1, imageData: png, cropJSON: nil)
        }
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<600 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    /// 取り直しの結果が一覧に入るまで待つ。
    private func waitForRefresh(_ s: RemoteLibraryState, after version: Int) async {
        await wait { s.booksVersion > version }
    }

    @Test("本の操作の後も、無限スクロールで読み込んだ分が残る", arguments: Edit.allCases)
    func editsKeepTheLoadedChunks(edit: Edit) async throws {
        let s = await twoChunks()
        let version = s.booksVersion
        try await perform(edit, on: s)
        await waitForRefresh(s, after: version)
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.page == 2)
        #expect(s.errorText == nil)
    }

    @Test("本の操作の後も、ページ表示のページが変わらない", arguments: Edit.allCases)
    func editsKeepThePage(edit: Edit) async throws {
        let s = makeState(.paged)
        s.page = 3
        await s.load()
        #expect(s.books.first?.id == 201)
        let version = s.booksVersion
        try await perform(edit, on: s)
        await waitForRefresh(s, after: version)
        #expect(s.page == 3)
        #expect(s.books.map(\.id) == Array(201...300))
    }

    @Test("表示する列が増えたら、読み込んだ分を保って取り直す")
    func newFieldsAreFetchedForTheLoadedChunks() async {
        let s = await twoChunks()
        let before = ListRefreshStub.requests.count
        let version = s.booksVersion
        s.requestFields(["genre"])
        await waitForRefresh(s, after: version)
        #expect(s.books.map(\.id) == Array(1...200))
        let new = ListRefreshStub.requests.dropFirst(before)
        #expect(new.map(\.page).sorted() == [1, 2])
        #expect(new.allSatisfy { $0.fields == "genre" })
    }

    @Test("列が減っただけなら取り直さない。読み始める前に決まった列は、最初の読み込みで取る")
    func fieldsAreNotFetchedTwice() async {
        let s = makeState(.infinite)
        s.requestFields(["genre", "memo"])
        // 取り直しが始まっていれば、要求が 1 件増える。
        await s.reload()
        #expect(ListRefreshStub.requests == [.init(page: 1, fields: "genre,memo")])
        s.requestFields(["genre"])
        await s.loadMore()
        #expect(ListRefreshStub.requests == [.init(page: 1, fields: "genre,memo"), .init(page: 2, fields: "genre")])
    }

    @Test("表紙の表示で読んだ後に表が出ると、表の列の値を取り直す")
    func theTableFetchesItsColumnsWhenItAppears() async throws {
        let s = await twoChunks()
        let db = try Database.openInMemory()
        try db.migrate()
        let settings = try LibrarySettings(database: db)
        settings.listViewColumns.insert(.memo)
        let version = s.booksVersion
        let before = ListRefreshStub.requests.count
        RemoteBookTableCoordinator(state: s, settings: settings).syncRequestedFields()
        await waitForRefresh(s, after: version)
        #expect(s.books.count == 200)
        #expect(ListRefreshStub.requests.dropFirst(before).allSatisfy { $0.fields.contains("memo") })
    }

    @Test("取り直しが混雑で断られたら、待って 1 回だけ取り直す")
    func aBusyRefreshIsRetriedOnce() async {
        let s = await twoChunks()
        ListRefreshStub.failNext([.busy])
        let before = ListRefreshStub.requests.count
        await s.liveReload()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.errorText == nil)
        #expect(ListRefreshStub.requests.count == before + 3)
    }

    @Test("新しい取り直しに追い越された取り直しの失敗は、帯に出さない")
    func aFailedRefreshThatWasOvertakenIsSilent() async {
        let s = await twoChunks()
        let gate = DispatchSemaphore(value: 0)
        ListRefreshStub.failNext([.server])
        ListRefreshStub.hold(gate)
        let before = ListRefreshStub.requests.count
        let older = Task { await s.liveReload() }
        await wait { ListRefreshStub.requests.count > before }
        ListRefreshStub.hold(nil)
        await s.liveReload()
        gate.signal()
        await older.value
        #expect(s.errorText == nil)
        #expect(s.books.map(\.id) == Array(1...200))
    }

    @Test("待つ間に追い越された取り直しは、もう一度送らない")
    func aBusyRefreshThatWasOvertakenIsNotResent() async {
        let s = await twoChunks()
        s.busyRetrySleep = { [weak s] _ in await s?.liveReload() }
        ListRefreshStub.failNext([.busy])
        let before = ListRefreshStub.requests.count
        await s.liveReload()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(s.errorText == nil)
        // 断られた 1 件と、追い越した取り直しの 2 件だけ。
        #expect(ListRefreshStub.requests.count == before + 3)
    }

    @Test("1 ページ目を待つ間に追い越された取り直しは、残りのページを読まない")
    func aRefreshOvertakenOnTheFirstPageStopsThere() async {
        let s = await twoChunks()
        let gate = DispatchSemaphore(value: 0)
        ListRefreshStub.hold(gate)
        let before = ListRefreshStub.requests.count
        let older = Task { await s.liveReload() }
        await wait { ListRefreshStub.requests.count > before }
        ListRefreshStub.hold(nil)
        await s.liveReload()
        gate.signal()
        await older.value
        // 追い越された 1 件と、追い越した取り直しの 2 件だけ。
        #expect(ListRefreshStub.requests.dropFirst(before).map(\.page).sorted() == [1, 1, 2])
        #expect(s.books.map(\.id) == Array(1...200))
    }

    /// 検索欄が変わってから読み直すまでには間がある。その間の取り直しは、前の語と新しい語の一覧を混ぜない。
    @Test("取り直しの間に検索欄が変わったら、残りのページを読まず、一覧も置き換えない")
    func aRefreshStopsWhenTheSearchTextChanges() async {
        let s = await twoChunks()
        let gate = DispatchSemaphore(value: 0)
        ListRefreshStub.hold(gate)
        let before = ListRefreshStub.requests.count
        let version = s.booksVersion
        let refresh = Task { await s.liveReload() }
        await wait { ListRefreshStub.requests.count > before }
        ListRefreshStub.hold(nil)
        s.query = "本"
        gate.signal()
        await refresh.value
        #expect(ListRefreshStub.requests.count == before + 1)
        #expect(s.booksVersion == version)
        #expect(s.errorText == nil)
    }

    @Test("混雑で待つ間に検索欄が変わったら、新しい語で送り直さない", arguments: [RemoteScrollMode.infinite, .paged])
    func aBusyRefreshIsNotResentWithAnotherSearchText(mode: RemoteScrollMode) async {
        let s = makeState(mode)
        await s.reload()
        s.busyRetrySleep = { [weak s] _ in await MainActor.run { s?.query = "本" } }
        ListRefreshStub.failNext([.busy])
        let before = ListRefreshStub.requests.count
        let version = s.booksVersion
        await s.liveReload()
        #expect(ListRefreshStub.requests.count == before + 1)
        #expect(s.booksVersion == version)
        #expect(s.errorText == nil)
    }

    @Test("2 ページ目が混雑で待つ間に検索欄が変わったら、新しい語のページを混ぜない", arguments: [["本"], ["本", ""]])
    func aLaterPageIsNotResentWithAnotherSearchText(typed: [String]) async {
        let s = await twoChunks()
        s.busyRetrySleep = { [weak s] _ in
            await MainActor.run { for text in typed { s?.query = text } }
        }
        ListRefreshStub.refuseOnce(page: 2)
        let before = ListRefreshStub.requests.count
        let version = s.booksVersion
        await s.liveReload()
        // 1 ページ目と、断られた 2 ページ目だけ。検索欄が元の語に戻っていても、間に変わっていれば捨てる。
        #expect(ListRefreshStub.requests.dropFirst(before).map(\.query) == ["", ""])
        #expect(s.booksVersion == version)
        #expect(s.errorText == nil)
    }

    @Test("検索欄が変わってから読み直すまでの間は、続きを読まない")
    func loadMoreWaitsForTheNewSearch() async {
        let s = await twoChunks()
        s.query = "本"
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(!ListRefreshStub.requests.contains { $0.query == "本" })
        // 読み直した後は、新しい語で続きを読む。
        await s.reload()
        await s.loadMore()
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(ListRefreshStub.requests.suffix(2) == [.init(page: 1, fields: "", query: "本"), .init(page: 2, fields: "", query: "本")])
    }

    @Test("続きを読む間に検索欄が変わったら、その失敗は帯に出さない")
    func aFailedLoadMoreForAnOldSearchIsSilent() async {
        let s = await twoChunks()
        let gate = DispatchSemaphore(value: 0)
        ListRefreshStub.failNext([.server])
        ListRefreshStub.hold(gate)
        let before = ListRefreshStub.requests.count
        let more = Task { await s.loadMore() }
        await wait { ListRefreshStub.requests.count > before }
        s.query = "本"
        gate.signal()
        await more.value
        #expect(s.errorText == nil)
    }

    @Test("検索欄が元の語に戻っても、変わったことが画面に伝わる")
    func aRevertedSearchTextIsStillAChange() {
        let s = makeState(.infinite)
        let version = s.queryVersion
        s.query = ""
        #expect(s.queryVersion == version)
        s.query = "本"
        s.query = ""
        #expect(s.queryVersion != version)
    }

    @Test("続きを読む間に検索欄が変わったら、前の語の続きも新しい語の続きも足さない", arguments: [false, true])
    func loadMoreStopsWhenTheSearchTextChanges(overtaken: Bool) async {
        let s = await twoChunks()
        let gate = DispatchSemaphore(value: 0)
        ListRefreshStub.hold(gate)
        let before = ListRefreshStub.requests.count
        let more = Task { await s.loadMore() }
        await wait { ListRefreshStub.requests.count > before }
        ListRefreshStub.hold(nil)
        // 位置を保つ取り直しに追い越された続きは、取り直そうとする。
        if overtaken { await s.liveReload() }
        s.query = "本"
        gate.signal()
        await more.value
        #expect(s.books.map(\.id) == Array(1...200))
        #expect(!ListRefreshStub.requests.contains { $0.query == "本" })
        #expect(s.errorText == nil)
    }

    @Test("開いたときに権限を確かめられなくても、本の操作の後の取り直しで確かめ直す")
    func theRoleIsResolvedAfterAnEdit() async {
        let s = await twoChunks()
        #expect(s.tier == .read)
        ListRefreshStub.answerMe(MeReply(tier: .edit, scope: .all))
        s.setRating(ids: [1], 3)
        await wait { s.tier == .edit }
        #expect(s.books.map(\.id) == Array(1...200))
    }
}
