// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryServerAPI
import LibraryStore
import RemoteClient
@testable import StackNest

/// `/books`・`/books/<id>`（PATCH）・`/books/<id>/detail`・`/books/<id>/direction`・`/facets/<列>`・`/libraries` に答える URLProtocol。ほかの道は 404。
/// 記録は URLSession のスレッドと main の両方から触るので `NSLock` で包む。
final class LiveUpdateStub: URLProtocol, @unchecked Sendable {
    enum Answer {
        case ok, status(Int), never
        /// 施錠の 403。
        case locked
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedAnswers: [Int: Answer] = [:]
    nonisolated(unsafe) private static var storedGates: [Int: DispatchSemaphore] = [:]
    nonisolated(unsafe) private static var storedDetailRequests: [Int] = []
    nonisolated(unsafe) private static var storedListRequests = 0
    nonisolated(unsafe) private static var storedListAnswer = Answer.ok
    nonisolated(unsafe) private static var storedTitle = "前"
    nonisolated(unsafe) private static var storedFacetAnswer = Answer.ok
    nonisolated(unsafe) private static var storedFacetRequests = 0
    nonisolated(unsafe) private static var storedListGate: DispatchSemaphore?
    nonisolated(unsafe) private static var storedFacetGate: DispatchSemaphore?
    nonisolated(unsafe) private static var storedLockedLibrary: String?

    static func reset() {
        lock.withLock {
            storedAnswers = [:]
            storedGates = [:]
            storedDetailRequests = []
            storedListRequests = 0
            storedListAnswer = .ok
            storedTitle = "前"
            storedFacetAnswer = .ok
            storedFacetRequests = 0
            storedListGate = nil
            storedFacetGate = nil
            storedLockedLibrary = nil
        }
    }
    /// 本ごとの詳細の答え方（無ければ 200）。`never` は答えない（取り消しを待つ）。
    static func answer(_ id: Int, with answer: Answer) { lock.withLock { storedAnswers[id] = answer } }
    static func answerList(with answer: Answer) { lock.withLock { storedListAnswer = answer } }
    static func answerFacets(with answer: Answer) { lock.withLock { storedFacetAnswer = answer } }
    /// 一覧（本 1 の 1 冊）と詳細で返す題名。
    static func setTitle(_ title: String) { lock.withLock { storedTitle = title } }
    /// この本の詳細の応答を、合図まで止める。
    static func hold(_ id: Int, until gate: DispatchSemaphore) { lock.withLock { storedGates[id] = gate } }
    /// 一覧・列の応答を、合図まで止める（nil で止めるのをやめる）。
    static func holdList(until gate: DispatchSemaphore?) { lock.withLock { storedListGate = gate } }
    static func holdFacets(until gate: DispatchSemaphore?) { lock.withLock { storedFacetGate = gate } }
    /// `GET /libraries` で、施錠中として返す書庫（nil なら 404）。
    static func lockLibrary(_ id: String) { lock.withLock { storedLockedLibrary = id } }
    static var facetRequests: Int { lock.withLock { storedFacetRequests } }
    /// 詳細の要求が来た本の id（来た順）。
    static var detailRequests: [Int] { lock.withLock { storedDetailRequests } }
    static var listRequests: Int { lock.withLock { storedListRequests } }

    private static func detail(_ id: Int, _ title: String) -> BookDetailDTO {
        BookDetailDTO(
            id: id, title: title, author: nil, genre: nil, path: nil,
            dateAdded: Date(timeIntervalSince1970: 0), playDate: nil, bookType: 0, fileType: 0, pages: 20,
            rating: 0, unseen: true, keywordA: nil, keywordB: nil, keywordC: nil, neta: nil, memo: nil,
            series: nil, volume: nil, coverImageName: nil, coverCropRectJSON: nil, pageDirection: nil)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        var status = 404
        var locked = false
        var body = Data("{}".utf8)
        var gate: DispatchSemaphore?
        let title = Self.lock.withLock { Self.storedTitle }
        if url.lastPathComponent == "detail", let id = Int(url.deletingLastPathComponent().lastPathComponent) {
            let answer = Self.lock.withLock { () -> Answer in
                Self.storedDetailRequests.append(id)
                gate = Self.storedGates[id]
                return Self.storedAnswers[id] ?? .ok
            }
            switch answer {
            case .never: return
            case .status(let code): status = code
            case .locked: (status, locked) = (403, true)
            case .ok:
                status = 200
                body = try! enc.encode(Self.detail(id, title))
            }
        } else if url.lastPathComponent == "books" {
            let answer = Self.lock.withLock { () -> Answer in
                Self.storedListRequests += 1
                gate = Self.storedListGate
                return Self.storedListAnswer
            }
            switch answer {
            case .never: return
            case .status(let code): status = code
            case .locked: (status, locked) = (403, true)
            case .ok:
                status = 200
                let book = BookListItemDTO(
                    id: 1, title: title, author: nil, series: nil, volume: nil, rating: 0, unseen: true, bookType: 0,
                    pages: 20, lastPage: 0, lastReadAt: nil, dateAdded: Date(timeIntervalSince1970: 0),
                    hasCover: false, coverVersion: nil, filename: "a.zip")
                body = try! enc.encode(BookPageDTO(items: [book], total: 1, page: 1, perPage: 100))
            }
        } else if request.httpMethod == "PATCH", let id = Int(url.lastPathComponent) {
            status = 200
            body = try! enc.encode(Self.detail(id, title))
        } else if url.lastPathComponent == "direction" {
            status = 200
        } else if url.path.contains("/facets/") {
            let answer = Self.lock.withLock { () -> Answer in
                Self.storedFacetRequests += 1
                gate = Self.storedFacetGate
                return Self.storedFacetAnswer
            }
            switch answer {
            case .never: return
            case .status(let code): status = code
            case .locked: (status, locked) = (403, true)
            case .ok:
                status = 200
                body = try! enc.encode(["値 \(url.lastPathComponent)"])
            }
        } else if url.lastPathComponent == "libraries",
                  let id = Self.lock.withLock({ Self.storedLockedLibrary }) {
            status = 200
            body = try! enc.encode([LibraryDTO(id: id, name: "テスト", locked: true, bookCount: 1)])
        }
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"].merging(
                                       locked ? [RemoteClientError.libraryLockedHeader: "1"] : [:]) { $1 })!
        // 止める応答は別のキューで待つ（読み込みのスレッドを塞ぐと、同じ session の他の要求まで止まる）。
        if let gate {
            DispatchQueue.global().async { [self, body] in
                gate.wait()
                respond(resp, body)
            }
        } else {
            respond(resp, body)
        }
    }
    override func stopLoading() {}

    private func respond(_ resp: HTTPURLResponse, _ body: Data) {
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// ほかの端末の編集が、列ブラウザと詳細ペインに反映されること。
@MainActor
@Suite("リモートの窓: ほかの端末の編集の反映", .serialized)
struct RemoteLiveUpdateTests {
    private func makeState() -> RemoteLibraryState {
        LiveUpdateStub.reset()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [LiveUpdateStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        return RemoteLibraryState(
            client: client, serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)",
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: .temporary())
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aBookChangeRefreshesTheColumns() async {
        let s = makeState()
        var keys = [s.facetRefreshKey]
        for id in 1...3 { s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: id)) }
        #expect(s.facetRefreshKey == keys[0])   // まとめる前は変わらない
        // 反映の後も、次のまとめ（200ms）が来ないことを見るまで鍵を追う。
        await waitUntil {
            if s.facetRefreshKey != keys.last { keys.append(s.facetRefreshKey) }
            return LiveUpdateStub.listRequests > 0
        }
        for _ in 0..<100 {
            if s.facetRefreshKey != keys.last { keys.append(s.facetRefreshKey) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(keys.count == 2)
        #expect(s.facetLiveVersion == 1)
        #expect(LiveUpdateStub.listRequests == 1)
    }

    @Test func settingsChangeDoesNotRefreshTheColumns() async {
        let s = makeState()
        let key = s.facetRefreshKey
        let token = s.settingsChangeToken
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitUntil { s.settingsChangeToken != token }
        #expect(s.settingsChangeToken != token)
        #expect(s.facetRefreshKey == key)
    }

    @Test func aFailedRefreshKeepsTheDetail() async {
        let s = makeState()
        await s.selectBook(1)
        #expect(s.detail?.id == 1)

        LiveUpdateStub.answer(1, with: .status(500))
        await s.selectBook(1)
        #expect(s.detail?.id == 1)

        // 取り直しの途中で取り消される（続けて届いたイベントが前の反映を取り消す形）。
        LiveUpdateStub.answer(1, with: .ok)
        await s.selectBook(1)
        LiveUpdateStub.answer(1, with: .never)
        let before = LiveUpdateStub.detailRequests.count
        let refresh = Task { await s.selectBook(1) }
        await waitUntil { LiveUpdateStub.detailRequests.count > before }
        refresh.cancel()
        await refresh.value
        #expect(s.detail?.id == 1)
    }

    /// 一時的でない失敗（本が無い・施錠・鍵の失効・権限なし）では、前の詳細を出し続けない。
    @Test(arguments: [LiveUpdateStub.Answer.status(404), .locked, .status(401), .status(403)])
    func aLastingFailureClearsTheDetail(_ answer: LiveUpdateStub.Answer) async {
        let s = makeState()
        await s.selectBook(1)
        #expect(s.detail?.id == 1)
        LiveUpdateStub.answer(1, with: answer)
        await s.selectBook(1)
        #expect(s.detail == nil)
    }

    @Test func aFailureForAnotherBookDoesNotShowTheOldDetail() async {
        let s = makeState()
        await s.selectBook(1)
        #expect(s.detail?.id == 1)
        LiveUpdateStub.answer(2, with: .status(500))
        await s.selectBook(2)
        #expect(s.selection == 2)
        #expect(s.detail == nil)
    }

    /// 選び替えた後に届いた前の本の応答は捨てる。
    @Test func aLateAnswerForThePreviousBookIsIgnored() async {
        let s = makeState()
        let gate = DispatchSemaphore(value: 0)
        LiveUpdateStub.hold(1, until: gate)
        let first = Task { await s.selectBook(1) }
        await waitUntil { LiveUpdateStub.detailRequests == [1] }
        await s.selectBook(2)
        #expect(s.detail?.id == 2)
        gate.signal()
        await first.value
        #expect(s.selection == 2)
        #expect(s.detail?.id == 2)
    }

    // MARK: 途中で取り消された反映

    /// 詳細の取り直しの途中で別の本の変化が届いても、次の反映で選んだ本の詳細が新しくなる。
    @Test func anInterruptedDetailRefreshIsFinishedLater() async {
        let s = makeState()
        await s.selectBook(1)
        LiveUpdateStub.answer(1, with: .never)
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 1))
        await waitUntil { LiveUpdateStub.detailRequests == [1, 1] }

        LiveUpdateStub.setTitle("後")
        LiveUpdateStub.answer(1, with: .ok)
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 2))
        await waitUntil { s.detail?.title == "後" }
        #expect(s.detail?.title == "後")
        #expect(LiveUpdateStub.detailRequests == [1, 1, 1])
    }

    /// 一覧の取り直しの途中で設定の変化が届いても、次の反映で一覧と詳細が新しくなる。
    @Test func anInterruptedListRefreshIsFinishedLater() async {
        let s = makeState()
        await s.liveReload()
        await s.selectBook(1)
        #expect(s.books.map(\.title) == ["前"])
        LiveUpdateStub.answerList(with: .never)
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 1))
        await waitUntil { LiveUpdateStub.listRequests == 2 }

        LiveUpdateStub.setTitle("後")
        LiveUpdateStub.answerList(with: .ok)
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitUntil { s.settingsChangeToken > 0 }
        #expect(s.books.map(\.title) == ["後"])
        #expect(s.detail?.title == "後")
    }

    /// まとめに設定の変化も入っていたら、それも次の反映に回る。
    @Test func anInterruptedSettingsRefreshIsFinishedLater() async {
        let s = makeState()
        LiveUpdateStub.answerList(with: .never)
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 1))
        await waitUntil { LiveUpdateStub.listRequests == 1 }
        #expect(s.settingsChangeToken == 0)

        LiveUpdateStub.answerList(with: .ok)
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 2))
        await waitUntil { s.settingsChangeToken > 0 }
        #expect(s.settingsChangeToken == 1)
    }

    /// 待つ間に選び替えた本の変化が届いていたら、前の本の予約で上書きしない。
    @Test func anInterruptedRefreshDoesNotReplaceANewerBook() async {
        let s = makeState()
        await s.selectBook(1)
        LiveUpdateStub.answer(1, with: .never)
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 1))
        await waitUntil { LiveUpdateStub.detailRequests == [1, 1] }
        await s.selectBook(2)

        LiveUpdateStub.setTitle("後")
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 2))
        await waitUntil { s.detail?.title == "後" }
        #expect(s.detail?.id == 2)
        #expect(s.detail?.title == "後")
    }

    /// 反映の途中で保守の進み具合が届いても、反映は取り消されず、列の取り直しも 1 回だけ。
    @Test func maintenanceProgressDoesNotInterruptARefresh() async {
        let s = makeState()
        await s.selectBook(1)
        let gate = DispatchSemaphore(value: 0)
        LiveUpdateStub.holdList(until: gate)
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 1))
        await waitUntil { LiveUpdateStub.listRequests == 1 }
        #expect(s.facetLiveVersion == 0)   // 列の取り直しは、一覧が取れてから
        LiveUpdateStub.setTitle("後")
        s.handleLiveEvent(.maintenanceProgress(library: s.libraryUUID, job: "metadata", done: 1, total: 2))
        LiveUpdateStub.holdList(until: nil)
        gate.signal()
        await waitUntil { s.detail?.title == "後" }
        try? await Task.sleep(for: .milliseconds(500))   // やり直しの反映（200ms 後）が来ないことを見る
        #expect(s.detail?.title == "後")
        #expect(LiveUpdateStub.listRequests == 1)
        #expect(LiveUpdateStub.detailRequests == [1, 1])
        #expect(s.facetLiveVersion == 1)
    }

    // MARK: 一括編集の終わりの反映

    /// 本 1 の一括編集を始め、終わりの詳細の取り直しで止めて、その間にほかの端末の編集を届ける。
    /// 200ms 後の反映が一括編集の間として抑えられるまで待ってから返す（残りは一括編集の終わりが引き受ける）。
    private func startBatchEditWithAPendingEvent(_ s: RemoteLibraryState, gate: DispatchSemaphore) async {
        s.tier = .edit
        await s.selectBook(1)
        LiveUpdateStub.hold(1, until: gate)
        s.startBatchEdit(ids: [1], patch: BookPatch(rating: 3))
        await waitUntil { LiveUpdateStub.detailRequests == [1, 1] }
        #expect(LiveUpdateStub.listRequests == 1)
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 1))
        try? await Task.sleep(for: .milliseconds(500))
        #expect(LiveUpdateStub.listRequests == 1)
    }

    /// 一括編集の終わりの反映が × で取り消されても、次のイベントを待たずに反映し直す。
    @Test func aCancelledRefreshAfterABatchEditIsFinishedLater() async {
        let s = makeState()
        let gate = DispatchSemaphore(value: 0)
        await startBatchEditWithAPendingEvent(s, gate: gate)
        LiveUpdateStub.answerList(with: .never)
        gate.signal()
        await waitUntil { LiveUpdateStub.listRequests == 2 }

        LiveUpdateStub.setTitle("後")
        LiveUpdateStub.answerList(with: .ok)
        gate.signal()   // 反映し直すときの詳細の分
        s.cancelActiveBatch()
        await waitUntil { s.detail?.title == "後" }
        #expect(s.books.map(\.title) == ["後"])
        #expect(s.detail?.title == "後")
        #expect(LiveUpdateStub.listRequests == 3)
        #expect(s.facetLiveVersion == 1)   // 取り消された反映では進まない
    }

    /// 普通に終わった一括編集では、間に届いた編集の反映は 1 回だけ。
    @Test func aFinishedBatchEditRefreshesOnlyOnce() async {
        let s = makeState()
        let gate = DispatchSemaphore(value: 0)
        await startBatchEditWithAPendingEvent(s, gate: gate)
        gate.signal()
        gate.signal()   // 反映での詳細の分
        await waitUntil { LiveUpdateStub.detailRequests.count == 3 }
        try? await Task.sleep(for: .milliseconds(500))   // 余分な反映（200ms 後）が来ないことを見る
        #expect(LiveUpdateStub.listRequests == 2)        // 一括編集の終わりの 1 回と、反映の 1 回
        #expect(LiveUpdateStub.detailRequests == [1, 1, 1])
        #expect(s.facetLiveVersion == 1)
    }

    // MARK: 列の値

    @Test func aFailedColumnRefreshKeepsTheLastValues() async {
        let s = makeState()
        #expect(await s.facetValues("author", [("genre", "a")]) == ["値 author"])
        LiveUpdateStub.answerFacets(with: .status(500))
        #expect(await s.facetValues("author", [("genre", "a")]) == ["値 author"])
        #expect(await s.facetValues("series", [("genre", "a")]) == [])   // 前に取れていない列
        // 取り消された取り直しでも捨てない。
        LiveUpdateStub.answerFacets(with: .never)
        let refresh = Task { await s.facetValues("author", [("genre", "a")]) }
        refresh.cancel()
        #expect(await refresh.value == ["値 author"])
    }

    enum Condition: CaseIterable { case upperColumn, filter, query, scope }

    @Test(arguments: Condition.allCases)
    func aFailureUnderAnotherConditionIsEmpty(_ changed: Condition) async {
        let s = makeState()
        #expect(await s.facetValues("author", [("genre", "a")]) == ["値 author"])
        var upper = [("genre", "a")]
        switch changed {
        case .upperColumn: upper = [("genre", "b")]
        case .filter: s.filterState.replaceSelection(for: BrowserPaneState.BrowseField.genre.rawValue, with: ["c"])
        case .query:
            s.query = "/ab/"
            await s.liveReload()
            #expect(s.acceptedSearchQuery == "/ab/")
        case .scope: s.sidebarSelection = .favorites(1)
        }
        LiveUpdateStub.answerFacets(with: .status(500))
        #expect(await s.facetValues("author", upper) == [])
    }

    /// 書庫を見る資格を失った失敗（施錠・鍵の失効・権限なし・書庫が閉じた）では、どの列の前の値も出し続けない。
    @Test(arguments: [LiveUpdateStub.Answer.locked, .status(401), .status(403), .status(404)])
    func losingAccessForgetsEveryColumn(_ answer: LiveUpdateStub.Answer) async {
        let s = makeState()
        #expect(await s.facetValues("author", []) == ["値 author"])
        #expect(await s.facetValues("series", []) == ["値 series"])
        LiveUpdateStub.answerFacets(with: answer)
        #expect(await s.facetValues("author", []) == [])
        LiveUpdateStub.answerFacets(with: .status(500))
        #expect(await s.facetValues("author", []) == [])
        #expect(await s.facetValues("series", []) == [])
    }

    /// 1 つの列だけの一時的でない失敗では、その列の値だけを捨て、並行で取っているほかの列はそのまま使う。
    @Test func aFailureOfOneColumnKeepsTheOthers() async {
        let s = makeState()
        #expect(await s.facetValues("author", []) == ["値 author"])
        #expect(await s.facetValues("genre", []) == ["値 genre"])
        let gate = DispatchSemaphore(value: 0)
        LiveUpdateStub.holdFacets(until: gate)
        let series = Task { await s.facetValues("series", []) }
        await waitUntil { LiveUpdateStub.facetRequests == 3 }

        LiveUpdateStub.holdFacets(until: nil)
        LiveUpdateStub.answerFacets(with: .status(400))
        #expect(await s.facetValues("author", []) == [])
        gate.signal()
        #expect(await series.value == ["値 series"])

        LiveUpdateStub.answerFacets(with: .status(500))
        #expect(await s.facetValues("author", []) == [])
        #expect(await s.facetValues("genre", []) == ["値 genre"])
        #expect(await s.facetValues("series", []) == ["値 series"])
    }

    /// 施錠をほかの要求で知ったときも、列の前の値を捨てる（鍵を持たずに開いた窓でも）。
    @Test func aLockSeenElsewhereForgetsTheColumns() async {
        let s = makeState()
        #expect(await s.facetValues("author", []) == ["値 author"])
        s.invalidateLibraryToken()
        LiveUpdateStub.answerFacets(with: .status(500))
        #expect(await s.facetValues("author", []) == [])
    }

    /// 捨てる前に出した要求の値は、後から届いても出さず、覚えもしない。
    @Test func valuesFetchedBeforeALockAreDropped() async {
        let s = makeState()
        let gate = DispatchSemaphore(value: 0)
        LiveUpdateStub.holdFacets(until: gate)
        let fetch = Task { await s.facetValues("author", []) }
        await waitUntil { LiveUpdateStub.facetRequests == 1 }
        s.invalidateLibraryToken()
        LiveUpdateStub.holdFacets(until: nil)
        gate.signal()
        #expect(await fetch.value == [])
        LiveUpdateStub.answerFacets(with: .status(500))
        #expect(await s.facetValues("author", []) == [])
    }

    /// 開いている書庫がほかの端末で施錠されたと分かったら、列の前の値を捨てる。
    @Test func aLockSetElsewhereForgetsTheColumns() async {
        let s = makeState()
        #expect(await s.facetValues("author", []) == ["値 author"])
        LiveUpdateStub.answerFacets(with: .status(500))
        LiveUpdateStub.lockLibrary(s.libraryUUID)
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        var values = ["値 author"]
        for _ in 0..<400 where !values.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
            values = await s.facetValues("author", [])
        }
        #expect(values == [])
    }

    // MARK: 読む方向

    @Test func aFailedRefreshAfterADirectionChangeKeepsTheDetail() async {
        let s = makeState()
        await s.selectBook(1)
        LiveUpdateStub.answer(1, with: .status(500))
        await s.setRemoteDirection(bookID: 1, direction: .rightToLeft)
        #expect(LiveUpdateStub.detailRequests == [1, 1])
        #expect(s.errorText == nil)
        #expect(s.detail?.id == 1)
    }
}
