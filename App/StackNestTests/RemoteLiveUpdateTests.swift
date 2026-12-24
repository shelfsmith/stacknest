// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryServerAPI
import RemoteClient
@testable import StackNest

/// `/books` と `/books/<id>/detail` に答える URLProtocol。ほかの道は 404。
/// 記録は URLSession のスレッドと main の両方から触るので `NSLock` で包む。
final class LiveUpdateStub: URLProtocol, @unchecked Sendable {
    enum DetailAnswer { case ok, status(Int), never }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedAnswers: [Int: DetailAnswer] = [:]
    nonisolated(unsafe) private static var storedGates: [Int: DispatchSemaphore] = [:]
    nonisolated(unsafe) private static var storedDetailRequests: [Int] = []
    nonisolated(unsafe) private static var storedListRequests = 0

    static func reset() {
        lock.withLock {
            storedAnswers = [:]
            storedGates = [:]
            storedDetailRequests = []
            storedListRequests = 0
        }
    }
    /// 本ごとの詳細の答え方（無ければ 200）。`never` は答えない（取り消しを待つ）。
    static func answer(_ id: Int, with answer: DetailAnswer) { lock.withLock { storedAnswers[id] = answer } }
    /// この本の詳細の応答を、合図まで止める。
    static func hold(_ id: Int, until gate: DispatchSemaphore) { lock.withLock { storedGates[id] = gate } }
    /// 詳細の要求が来た本の id（来た順）。
    static var detailRequests: [Int] { lock.withLock { storedDetailRequests } }
    static var listRequests: Int { lock.withLock { storedListRequests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        var status = 404
        var body = Data("{}".utf8)
        var gate: DispatchSemaphore?
        if url.lastPathComponent == "detail", let id = Int(url.deletingLastPathComponent().lastPathComponent) {
            let answer = Self.lock.withLock { () -> DetailAnswer in
                Self.storedDetailRequests.append(id)
                gate = Self.storedGates[id]
                return Self.storedAnswers[id] ?? .ok
            }
            switch answer {
            case .never: return
            case .status(let code): status = code
            case .ok:
                status = 200
                body = try! enc.encode(BookDetailDTO(
                    id: id, title: "本 \(id)", author: nil, genre: nil, path: nil,
                    dateAdded: Date(timeIntervalSince1970: 0), playDate: nil, bookType: 0, fileType: 0, pages: 20,
                    rating: 0, unseen: true, keywordA: nil, keywordB: nil, keywordC: nil, neta: nil, memo: nil,
                    series: nil, volume: nil, coverImageName: nil, coverCropRectJSON: nil, pageDirection: nil))
            }
        } else if url.lastPathComponent == "books" {
            Self.lock.withLock { Self.storedListRequests += 1 }
            status = 200
            body = try! enc.encode(BookPageDTO(items: [], total: 0, page: 1, perPage: 100))
        }
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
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
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil))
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

    @Test func aMissingBookClearsTheDetail() async {
        let s = makeState()
        await s.selectBook(1)
        #expect(s.detail?.id == 1)
        LiveUpdateStub.answer(1, with: .status(404))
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
}
