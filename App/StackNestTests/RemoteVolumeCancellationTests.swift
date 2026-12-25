// SPDX-License-Identifier: MIT
import AppKit
import Testing
import Foundation
import AppCore
import EPUBAdapter
import LibraryServerAPI
import LibraryStore
import RemoteClient
@testable import StackNest

/// G74 Task 3a: リモートの巻送りの試験用の URLProtocol。道（`/adjacent`・`/manifest`）ごとに、
/// 返す・止めておく・失敗させるを選ぶ。止めた要求は取り消されるまで応答しない（固定の sleep は使わない）。
/// `G74RemoteOpenStub` とは静的な状態を分ける（スイート同士が並んで走っても混ざらない）。
final class G74RemoteVolumeStub: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case data(Data)
        case hold
        case fail(URLError.Code)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedReplies: [String: Reply] = [:]
    nonisolated(unsafe) private static var storedPaths: [String] = []

    static var replies: [String: Reply] {
        get { lock.withLock { storedReplies } }
        set { lock.withLock { storedReplies = newValue } }
    }
    static var paths: [String] {
        get { lock.withLock { storedPaths } }
        set { lock.withLock { storedPaths = newValue } }
    }

    static func reset() {
        replies = [:]
        paths = []
    }

    static func requested(_ suffix: String) -> Bool { paths.contains { $0.hasSuffix(suffix) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let path = url.path
        let reply = Self.lock.withLock { () -> Reply in
            Self.storedPaths.append(path)
            return Self.storedReplies.first { path.hasSuffix($0.key) }?.value ?? .data(Data("{}".utf8))
        }
        switch reply {
        case .hold:
            return   // never answers; URLSession cancels it when the task is cancelled
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .data(let body):
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(body.count)"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

/// G74 Task 3a: リモートの巻送り（EPUB の窓の次の巻・画像ビューアの次の巻）を途中で取り消したら、
/// 「次の巻なし」も「開けません」も出さない（`.cancelled`）。本当に次の巻が無いとき・本当の失敗は今までどおり。
/// 入口: `resolveRemoteEPUBSibling`・`resolveRemoteVolume`・`fetchSiblingManifest`（G74 で internal にした）。
/// 巻送りは `beginOpen` を通らない（開き中の登録を作らない）ので、「もう一度」は同じ巻送りがまた解決できることで確かめる。
@MainActor
@Suite("G74: リモートの巻送りの取り消し", .serialized)
struct RemoteVolumeCancellationTests {
    struct Env {
        let state: RemoteLibraryState
        let temp: TemporaryDefaults
        var offlineDir: URL?
        func cleanup() {
            temp.remove()
            if let offlineDir { try? FileManager.default.removeItem(at: offlineDir) }
        }
    }

    /// - Parameter downloadedNext: 次の巻（`nextID`）を `.epub` としてダウンロード済みにした一時の保存先を使う。
    private func makeEnv(downloadedNext: Bool = false) throws -> Env {
        G74RemoteVolumeStub.reset()
        let temp = TemporaryDefaults("g74-remote-volume")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [G74RemoteVolumeStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let serverID = UUID()
        let libraryUUID = UUID().uuidString   // OfflineStore は UUID の形の書庫 ID だけを受け付ける
        let offlineDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("g74-remote-volume-offline-\(UUID().uuidString)", isDirectory: true)
        let store = OfflineStore(baseDirectory: offlineDir)
        if downloadedNext {
            let detail = BookDetailDTO(id: Self.nextID, title: "次の巻", author: nil, genre: nil, path: nil,
                dateAdded: Date(timeIntervalSince1970: 0), playDate: nil, bookType: 0, fileType: 2,
                pages: nil, rating: 0, unseen: true, keywordA: nil, keywordB: nil, keywordC: nil,
                neta: nil, memo: nil, series: "シリーズ", volume: 2, coverImageName: nil,
                coverCropRectJSON: nil, pageDirection: nil)
            try store.save(detail, serverID: serverID, libraryUUID: libraryUUID, libraryName: "テスト",
                           fileExtension: "epub", fileData: Data("not really an epub".utf8), coverData: nil)
        }
        let s = RemoteLibraryState(
            client: client, serverID: serverID, libraryUUID: libraryUUID,
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            offlineStore: store,
            prefs: .temporary())
        s.viewerSettings = ViewerSettings(defaults: temp.defaults)
        return Env(state: s, temp: temp, offlineDir: offlineDir)
    }

    static let currentID = 10
    static let nextID = 11

    private static func sibling(filename: String) -> BookListItemDTO {
        BookListItemDTO(
            id: nextID, title: "次の巻", author: nil, series: "シリーズ", volume: 2,
            rating: 0, unseen: true, bookType: 0, pages: 3, lastPage: 0,
            lastReadAt: nil, dateAdded: Date(timeIntervalSince1970: 1_700_000_000), hasCover: false,
            coverVersion: nil, filename: filename)
    }

    private static func encode<T: Encodable>(_ value: T) -> Data {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return try! e.encode(value)
    }

    private static func adjacent(_ book: BookListItemDTO?) -> G74RemoteVolumeStub.Reply {
        .data(encode(AdjacentVolumeReply(book: book)))
    }

    private static var zipManifest: G74RemoteVolumeStub.Reply {
        .data(encode(ManifestDTO(pageCount: 3, direction: "rtl", format: "archive", etag: "e-1")))
    }

    // MARK: - 試験の Task で包んで走らせる（取り消せるように）

    /// 解決の結果は Sendable でない（用意済みの reader・content を持つ）ので、Task の中で名前に写して返す。
    private func startEPUBSibling(_ env: Env, reader: (any EPUBReading)? = EPUBAdapter.reader) -> Task<String, Never> {
        let state = env.state
        return Task { @MainActor in
            let r = await state.resolveRemoteEPUBSibling(after: Self.currentID, direction: .next, reader: reader)
            switch r {
            case .swapIn: r.discard(); return "swapIn"
            case .reopen(let row): return "reopen:\(row.id)"
            case .noSibling: return "noSibling"
            case .failed: return "failed"
            case .cancelled: return "cancelled"
            }
        }
    }

    private func startVolume(_ env: Env, reader: (any EPUBReading)? = EPUBAdapter.reader) -> Task<String, Never> {
        let state = env.state
        return Task { @MainActor in
            switch await state.resolveRemoteVolume(after: Self.currentID, direction: "next", reader: reader) {
            case nil: return "nil"
            case .swap(let nv)?: return "swap:\(nv.book.id)"
            case .openInEPUBReader(let row)?: return "openInEPUBReader:\(row.id)"
            case .unavailable?: return "unavailable"
            case .cancelled?: return "cancelled"
            }
        }
    }

    // MARK: - EPUB の窓の巻送り（resolveRemoteEPUBSibling）

    @Test("EPUB の窓: 隣の巻を尋ねている途中で取り消すと .cancelled（「次の巻なし」にしない）。また解決できる")
    func epubSiblingCancelDuringAdjacent() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": .hold]
        let task = startEPUBSibling(env)
        try await waitUntil("adjacent requested") { G74RemoteVolumeStub.requested("/adjacent") }
        task.cancel()
        let result = await task.value
        #expect(result == "cancelled")
        #expect(env.state.errorText == nil)
        // 取り消しの後も、同じ巻送りはまた解決できる（何も居残らない）。
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.zip")),
                                       "/manifest": Self.zipManifest]
        #expect(await startEPUBSibling(env).value == "reopen:\(Self.nextID)")
    }

    @Test("対: EPUB の窓で本当に次の巻が無ければ、今までどおり .noSibling")
    func epubSiblingReallyNone() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(nil)]
        #expect(await startEPUBSibling(env).value == "noSibling")
    }

    @Test("対: EPUB の窓で隣の巻を尋ねるのが回線の切断で失敗したら、今までどおり .failed（「開けません」）")
    func epubSiblingOfflineFails() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": .fail(.notConnectedToInternet)]
        #expect(await startEPUBSibling(env).value == "failed")
    }

    @Test("EPUB の窓: 次の巻の manifest を取っている途中で取り消すと .cancelled（「開けません」にしない）")
    func epubSiblingCancelDuringManifest() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.epub")),
                                       "/manifest": .hold]
        let task = startEPUBSibling(env)
        try await waitUntil("manifest requested") { G74RemoteVolumeStub.requested("/manifest") }
        task.cancel()
        #expect(await task.value == "cancelled")
        #expect(env.state.errorText == nil)
    }

    @Test("対: EPUB の窓で未 DL の次の巻の manifest が回線の切断で取れなければ、今までどおり .failed")
    func epubSiblingManifestOfflineFails() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.epub")),
                                       "/manifest": .fail(.notConnectedToInternet)]
        #expect(await startEPUBSibling(env).value == "failed")
    }

    // MARK: - 画像ビューアの巻送り（resolveRemoteVolume）

    @Test("画像ビューア: 隣の巻を尋ねている途中で取り消すと .cancelled（nil＝「次の巻なし」にしない）。また解決できる")
    func volumeCancelDuringAdjacent() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": .hold]
        let task = startVolume(env)
        try await waitUntil("adjacent requested") { G74RemoteVolumeStub.requested("/adjacent") }
        task.cancel()
        #expect(await task.value == "cancelled")
        #expect(env.state.errorText == nil)
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.zip")),
                                       "/manifest": Self.zipManifest]
        #expect(await startVolume(env).value == "swap:\(Self.nextID)")
    }

    @Test("対: 画像ビューアで本当に次の巻が無ければ、今までどおり nil（「次の巻なし」）")
    func volumeReallyNone() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(nil)]
        #expect(await startVolume(env).value == "nil")
    }

    @Test("対: 画像ビューアで隣の巻を尋ねるのが回線の切断で失敗したら、今までどおり .unavailable（「開けません」）")
    func volumeOfflineIsUnavailable() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": .fail(.notConnectedToInternet)]
        #expect(await startVolume(env).value == "unavailable")
    }

    @Test("画像ビューア: 次の巻の manifest を取っている途中で取り消すと .cancelled（「開けません」にしない）")
    func volumeCancelDuringManifest() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.zip")),
                                       "/manifest": .hold]
        let task = startVolume(env)
        try await waitUntil("manifest requested") { G74RemoteVolumeStub.requested("/manifest") }
        task.cancel()
        #expect(await task.value == "cancelled")
        #expect(env.state.errorText == nil)
    }

    @Test("対: 画像ビューアで次の巻の manifest が回線の切断で取れなければ、今までどおり .unavailable")
    func volumeManifestOfflineIsUnavailable() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.zip")),
                                       "/manifest": .fail(.notConnectedToInternet)]
        #expect(await startVolume(env).value == "unavailable")
    }

    // MARK: - fetchSiblingManifest

    @Test("manifest の取得の途中で取り消すと .cancelled（.unavailable にしない）")
    func fetchSiblingManifestCancel() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/manifest": .hold]
        let state = env.state
        let task = Task { @MainActor () -> Bool in
            if case .cancelled = await state.fetchSiblingManifest(Self.nextID) { return true }
            return false
        }
        try await waitUntil("manifest requested") { G74RemoteVolumeStub.requested("/manifest") }
        task.cancel()
        #expect(await task.value)
    }

    @Test("対: manifest の取得が回線の切断で失敗したら、今までどおり .unavailable")
    func fetchSiblingManifestOffline() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/manifest": .fail(.notConnectedToInternet)]
        guard case .unavailable = await env.state.fetchSiblingManifest(Self.nextID) else {
            Issue.record("expected .unavailable")
            return
        }
    }

    // MARK: - 最終レビュー: ダウンロード済みの次の巻の判定・遅れて届いた manifest

    /// 取り消されるまで待ち、その後で（取り消しに気づかずに）manifest を返す取得。
    private final class LateManifest: @unchecked Sendable {
        let entered = G74Entered()
        let manifest: ManifestDTO
        init(_ manifest: ManifestDTO) { self.manifest = manifest }
        func fetch(_ id: Int) async throws -> ManifestDTO {
            entered.mark()
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(600)) }
            return manifest
        }
    }

    private static var epubManifest: ManifestDTO {
        ManifestDTO(pageCount: 0, direction: "rtl", format: "epub", etag: "e-epub")
    }

    @Test("画像ビューア: ダウンロード済みの次の巻（.epub）の判定の途中で取り消すと .cancelled（EPUB の窓へ回さない）")
    func volumeDownloadedProbeCancelled() async throws {
        let env = try makeEnv(downloadedNext: true)
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.epub"))]
        let reader = G74FakeEPUBReader(step: .holdThenThrowCancellation)
        let task = startVolume(env, reader: reader)
        try await waitUntil("probe entered") { reader.entered.value }
        task.cancel()
        #expect(await task.value == "cancelled")
        #expect(env.state.errorText == nil)
        #expect(!G74RemoteVolumeStub.requested("/manifest"))
    }

    @Test("対: 画像ビューアでダウンロード済みの次の巻の判定に失敗（取り消しではない）したら、今までどおり EPUB の窓へ")
    func volumeDownloadedProbeFailureStillOpensTheEPUBReader() async throws {
        let env = try makeEnv(downloadedNext: true)
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.epub"))]
        let reader = G74FakeEPUBReader(step: .fail(EPUBAdapterError.cannotOpen("broken")))
        #expect(await startVolume(env, reader: reader).value == "openInEPUBReader:\(Self.nextID)")
    }

    @Test("EPUB の窓: ダウンロード済みの次の巻の判定の途中で取り消すと .cancelled")
    func epubSiblingDownloadedProbeCancelled() async throws {
        let env = try makeEnv(downloadedNext: true)
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.epub"))]
        let late = LateManifest(Self.epubManifest)
        env.state.siblingManifestFetchOverride = { try await late.fetch($0) }
        let reader = G74FakeEPUBReader(step: .holdThenThrowCancellation)
        let task = startEPUBSibling(env, reader: reader)
        try await waitUntil("probe entered") { reader.entered.value }
        task.cancel()
        #expect(await task.value == "cancelled")
        #expect(!late.entered.value, "取り消した判定のまま manifest を取りに行った")
        #expect(env.state.testTakeManifestHandoff(bookID: Self.nextID) == nil)
    }

    @Test("画像ビューア: 取り消した後に manifest が遅れて届いても巻を替えず、EPUB の窓へも回さず、預けない")
    func volumeLateManifestAfterCancel() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.epub"))]
        let late = LateManifest(Self.epubManifest)
        env.state.siblingManifestFetchOverride = { try await late.fetch($0) }
        let task = startVolume(env)
        try await waitUntil("manifest fetch entered") { late.entered.value }
        task.cancel()
        #expect(await task.value == "cancelled")
        #expect(env.state.errorText == nil)
        #expect(env.state.testTakeManifestHandoff(bookID: Self.nextID) == nil, "取り消したのに manifest を預けた")
    }

    @Test("画像ビューア: 取り消した後に画像の本の manifest が遅れて届いても巻を替えない")
    func volumeLateArchiveManifestAfterCancel() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.zip"))]
        let late = LateManifest(ManifestDTO(pageCount: 3, direction: "rtl", format: "archive", etag: "e-1"))
        env.state.siblingManifestFetchOverride = { try await late.fetch($0) }
        let task = startVolume(env)
        try await waitUntil("manifest fetch entered") { late.entered.value }
        task.cancel()
        #expect(await task.value == "cancelled")
    }

    @Test("EPUB の窓: 取り消した後に manifest が遅れて届いても開き直さず、預けない")
    func epubSiblingLateManifestAfterCancel() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.zip"))]
        let late = LateManifest(ManifestDTO(pageCount: 3, direction: "rtl", format: "archive", etag: "e-1"))
        env.state.siblingManifestFetchOverride = { try await late.fetch($0) }
        let task = startEPUBSibling(env)
        try await waitUntil("manifest fetch entered") { late.entered.value }
        task.cancel()
        #expect(await task.value == "cancelled")
        #expect(env.state.testTakeManifestHandoff(bookID: Self.nextID) == nil, "取り消したのに manifest を預けた")
    }

    @Test("対: 取り消さなければ、差し替えた取得の manifest で今までどおり EPUB の窓へ回し、預ける")
    func volumeOverrideManifestWithoutCancel() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteVolumeStub.replies = ["/adjacent": Self.adjacent(Self.sibling(filename: "v2.epub"))]
        let m = Self.epubManifest
        env.state.siblingManifestFetchOverride = { _ in m }
        #expect(await startVolume(env).value == "openInEPUBReader:\(Self.nextID)")
        #expect(env.state.testTakeManifestHandoff(bookID: Self.nextID) != nil)
    }

    // MARK: - 受け手: 画像ビューアの窓

    private struct SolidPNGContent: BookContent {
        let count: Int
        var pageCount: Int { get async throws { count } }
        func imageData(at page: Int) async throws -> Data { Self.png }
        static let png: Data = {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            return rep.representation(using: .png, properties: [:])!
        }()
    }

    final class Box { var resolves = 0; var closed = false; var opened: [Int] = [] }

    @Test("画像ビューアの窓: .cancelled なら何も出さず今の巻のまま。次の巻送りはまた解決に行く")
    func imageViewerIgnoresCancelled() async throws {
        let box = Box()
        let c = ViewerWindowController(
            content: SolidPNGContent(count: 3), book: .g51Fixture(id: 1, title: "t"), pageCount: 3,
            options: ViewerOptions(pageDirection: .leftToRight, endOfBookBehavior: .stop),
            initialState: ResolvedViewerState(spreadEnabled: false, coverOffset: false, lastPage: 0, overrides: [:]),
            loadNextVolume: { _ in
                box.resolves += 1
                return box.resolves == 1 ? .cancelled : nil
            },
            loadPrevVolume: { _ in nil },
            persistState: { _, _, _, _, _ in },
            persistPageOverride: { _, _, _ in },
            suppressResumeDialog: true)
        try await waitUntil { !c.hasPendingDisplay }
        defer { c.window?.close() }
        c.onOpenInEPUBReader = { box.opened.append($0.id) }
        c.onClose = { box.closed = true }
        c.perform(.nextVolume)
        // 1 回目（取り消し）の処理が終わるまで 2 回目は無視される。押し直し続け、通った（HUD が出た）ことで終わりを知る。
        try await waitUntil {
            if c.lastHUDNote == nil { c.perform(.nextVolume) }
            return c.lastHUDNote != nil
        }
        #expect(box.resolves == 2)
        // HUD に出たのは 2 回目（本当に無い）の「次の巻なし」だけ。取り消しでは何も出ていない。
        #expect(c.lastHUDNote == "次の巻なし")
        #expect(box.opened.isEmpty)
        #expect(!box.closed)
    }
}
