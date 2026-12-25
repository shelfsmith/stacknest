// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryServerAPI
import LibraryStore
import RemoteClient
@testable import StackNest

/// G74 Task 3b: リモートの画像の本を開く・外部ビューアへ渡す試験用の URLProtocol。道（`/manifest`・`/detail`・
/// `/progress`・`/viewer-token` など）ごとに、返す・止めておく・失敗させるを選ぶ。止めた要求は取り消されるまで応答しない
/// （固定の sleep は使わない）。静的な状態は他の Suite の stub と分ける（並行に走る Suite が互いに汚さないように）。
final class G74RemoteImageStub: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case data(Data)
        case hold
        case fail(URLError.Code)
        case status(Int)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedReplies: [String: Reply] = [:]
    nonisolated(unsafe) private static var storedPaths: [String] = []

    /// 道の末尾 → 応答。無い道は 200 `{}`。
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
        case .status(let status):
            let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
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

/// G74 Task 3b: リモートの画像の本を内蔵ビューアで開く途中・外部ビューアへ渡す途中で取り消したら、何も出さない
/// （内蔵ビューアへ倒さない・窓を開かない・外部ビューアへ渡さない・エラーの帯なし）。manifest の 2 秒の見切り
/// （時間切れ）と本当の失敗は今までどおり。
///
/// `HelperLauncher.launch` は差し替えない（差し替えは `ExternalViewerSyncWiringTests` の 1 つの Suite だけ）。
/// 外部ビューアへ渡そうとしたかは `viewerHandoff` の差し替え（`isLocalEndpointRunning` の呼び出し）で、
/// 内蔵ビューアへ倒したかは `builtInOpenOverride` で数える。どの試験も鍵の発行（`/viewer-token`）を成功させないので、
/// 本物の起動には届かない。
@MainActor
@Suite("G74: リモートの画像の本を開く・外部ビューアへ渡す途中の取り消し", .serialized)
struct RemoteImageOpenCancellationTests {
    final class Calls {
        var endpointChecks = 0
        var lastReads = 0
        /// 127.0.0.1 の口が動いているか（false なら鍵を出してもらう前に内蔵へ倒れる）。
        var endpointRunning = false
        var fallbacks: [(bookID: Int, manifest: ManifestDTO?)] = []
    }

    struct Env {
        let state: RemoteLibraryState
        let identity: ViewerIdentity
        let calls: Calls
        let temp: TemporaryDefaults
        let base: URL
        func cleanup() {
            temp.remove()
            try? FileManager.default.removeItem(at: base)
        }
    }

    static let bookID = 743

    /// - Parameter byReference: 同期 ON・外部ビューアで画像を開く設定にする（使える偽のビューアを置く）。
    private func makeEnv(byReference: Bool) throws -> Env {
        G74RemoteImageStub.reset()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("g74-remote-image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let viewerApp = base.appendingPathComponent("FakeViewer.app", isDirectory: true)
        try FileManager.default.createDirectory(at: viewerApp, withIntermediateDirectories: true)
        try ExternalViewerSyncWiringTests.declareReferenceSupport(viewerApp)
        let temp = TemporaryDefaults("g74-remote-image")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [G74RemoteImageStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let serverID = UUID()
        let libraryUUID = "LIB-\(UUID().uuidString)"
        let s = RemoteLibraryState(
            client: client, serverID: serverID, libraryUUID: libraryUUID,
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: .temporary())
        let settings = ViewerSettings(defaults: temp.defaults)
        if byReference {
            settings.useBuiltInImageViewer = false
            settings.externalViewerAppPath = viewerApp.path
            settings.syncsReadingPositionWithExternalViewer = true
        }
        s.viewerSettings = settings
        let calls = Calls()
        s.viewerHandoff = ExternalViewerHandoff(
            tokens: ViewerTokenStore(defaults: temp.defaults),
            references: BookReferenceStore(baseDirectory: base.appendingPathComponent("AppSupport")),
            localPort: { 4321 },
            isLocalEndpointRunning: { calls.endpointChecks += 1; return calls.endpointRunning },
            recordLastRead: { _ in calls.lastReads += 1 },
            now: { Date() },
            relays: ViewerRelayRegistry(),
            relaysRemoteBooks: true,
            sleep: { _ in throw CancellationError() },
            useRecheckInterval: .seconds(5),
            useRecheckLimit: .zero,
            confirmedViewers: ConfirmedViewerStore(defaults: temp.defaults),
            startRelayPrefetch: { _, _ in })
        s.offlineLastPageOverride = { _ in nil }
        s.builtInOpenOverride = { book, manifest in calls.fallbacks.append((book.id, manifest)) }
        let identity = ViewerIdentity.remote(serverID: serverID.uuidString, libraryUUID: libraryUUID, bookID: Self.bookID)
        return Env(state: s, identity: identity, calls: calls, temp: temp, base: base)
    }

    private var imageBook: BookListItemDTO {
        BookListItemDTO(
            id: Self.bookID, title: "画像の本", author: nil, series: nil, volume: nil,
            rating: 0, unseen: true, bookType: 0, pages: 20, lastPage: 0,
            lastReadAt: nil, dateAdded: Date(), hasCover: false, coverVersion: nil,
            filename: "a.zip")
    }

    private var archiveManifest: ManifestDTO {
        ManifestDTO(pageCount: 20, direction: "ltr", format: "archive", etag: "e-\(UUID().uuidString)")
    }

    private func startByReference(_ env: Env, handed: ManifestDTO?) -> Task<Void, Never> {
        let state = env.state, book = imageBook
        return Task { @MainActor in
            await state.openByReference(book: book, resumeDirect: true, handedManifest: handed)
        }
    }

    private func startBuiltIn(_ env: Env, handed: ManifestDTO?) -> Task<Void, Never> {
        let state = env.state, identity = env.identity, book = imageBook
        return Task { @MainActor in
            await state.runBuiltInOpen(book: book, identity: identity, resumeDirect: true,
                                       handedManifest: handed, downloaded: nil, offline: nil)
        }
    }

    /// 外部ビューアへ渡す途中で取り消した後: 内蔵へ倒さない・外部ビューアへ渡さない・エラーの帯なし・窓なし。
    private func expectQuietHandoff(_ env: Env) {
        #expect(env.state.errorText == nil)
        #expect(env.calls.fallbacks.isEmpty, "取り消したのに内蔵ビューアへ倒れた")
        #expect(env.calls.endpointChecks == 0, "取り消したのに外部ビューアへ渡そうとした")
        #expect(env.calls.lastReads == 0)
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false)
    }

    /// 内蔵の道で取り消した後: エラーの帯なし・窓なし・「開き中」が外れている（同じ本をまた開ける）。
    private func expectQuietBuiltIn(_ env: Env) {
        #expect(env.state.errorText == nil)
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false)
        #expect(env.calls.endpointChecks == 0)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity), "「開き中」が残っている")
        ViewerWindowRegistry.shared.cancelOpen(env.identity)
    }

    // MARK: - 外部ビューアへ渡す道（openByReference）

    @Test("ダウンロード済みの本で manifest の見切りの待ち中に取り消す: 内蔵へ倒れず何も出さない")
    func cancelDuringDownloadedManifestWaitStaysQuiet() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        env.state.offlineLastPageOverride = { _ in 3 }
        env.state.downloadedManifestWaitLimit = .seconds(600)   // the timeout must not win against the cancel
        G74RemoteImageStub.replies = ["/manifest": .hold]
        let task = startByReference(env, handed: nil)
        try await waitUntil("manifest requested") { G74RemoteImageStub.requested("/manifest") }
        task.cancel()
        await task.value
        expectQuietHandoff(env)
        // その後に同じ本を開ける（見切りで手元のコピーへ倒れる、今までの道に入る）。
        env.state.downloadedManifestWaitLimit = .milliseconds(50)
        await startByReference(env, handed: nil).value
        #expect(env.calls.fallbacks.count == 1)
    }

    @Test("対: manifest が 2 秒の見切り（時間切れ）に掛かったら、今までどおり内蔵ビューアが手元のコピーを開く")
    func downloadedManifestTimeoutStillOpensTheLocalCopy() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        env.state.offlineLastPageOverride = { _ in 3 }
        env.state.downloadedManifestWaitLimit = .milliseconds(50)
        G74RemoteImageStub.replies = ["/manifest": .hold]
        await startByReference(env, handed: nil).value
        #expect(env.calls.fallbacks.count == 1, "時間切れは取り消しではない。内蔵ビューアへ任せる")
        #expect(env.calls.fallbacks.first?.bookID == Self.bookID)
        #expect(env.calls.fallbacks.first?.manifest == nil)
        #expect(env.calls.endpointChecks == 0)
        #expect(env.state.errorText == nil)
    }

    @Test("見切りの既定は 2 秒のまま")
    func downloadedManifestWaitDefaultIsTwoSeconds() throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        #expect(env.state.downloadedManifestWaitLimit == .seconds(2))
        #expect(RemoteLibraryState.downloadedManifestWait == .seconds(2))
    }

    @Test("manifest の取得中に取り消す（ダウンロード済みのコピーなし）: 内蔵へ倒れず何も出さない")
    func cancelDuringManifestFetchStaysQuiet() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/manifest": .hold]
        let task = startByReference(env, handed: nil)
        try await waitUntil("manifest requested") { G74RemoteImageStub.requested("/manifest") }
        task.cancel()
        await task.value
        expectQuietHandoff(env)
    }

    @Test("対: manifest の取得が回線の切断で失敗したら、今までどおり内蔵ビューアへ任せる")
    func manifestFailureStillFallsBackToBuiltIn() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/manifest": .fail(.notConnectedToInternet)]
        await startByReference(env, handed: nil).value
        #expect(env.calls.fallbacks.count == 1)
        #expect(env.calls.endpointChecks == 0)
    }

    @Test("渡す前の本の詳細の取得中に取り消す: 外部ビューアへ渡さず、位置も書かない")
    func cancelDuringDetailDoesNotHandOff() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/detail": .hold]
        let task = startByReference(env, handed: archiveManifest)
        try await waitUntil("detail requested") { G74RemoteImageStub.requested("/detail") }
        task.cancel()
        await task.value
        expectQuietHandoff(env)
        #expect(!G74RemoteImageStub.requested("/progress"), "取り消した後に開く位置を書いた")
        // その後に同じ本を開ける（口が止まっている設定なので、渡そうとして内蔵へ倒れる）。
        G74RemoteImageStub.replies = [:]
        await startByReference(env, handed: archiveManifest).value
        #expect(env.calls.endpointChecks == 1)
    }

    @Test("対: 本の詳細の取得が失敗しただけなら、今までどおり外部ビューアへ渡そうとする")
    func detailFailureStillHandsOff() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/detail": .fail(.notConnectedToInternet)]
        await startByReference(env, handed: archiveManifest).value
        #expect(env.calls.endpointChecks == 1)
    }

    @Test("渡す前の開く位置の書き込み中に取り消す: 外部ビューアへ渡さない")
    func cancelDuringProgressDoesNotHandOff() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/progress": .hold]
        let task = startByReference(env, handed: archiveManifest)
        try await waitUntil("progress requested") { G74RemoteImageStub.requested("/progress") }
        task.cancel()
        await task.value
        expectQuietHandoff(env)
    }

    @Test("鍵を出してもらう途中で取り消す: 内蔵へ倒れず、理由の帯も出さない")
    func cancelDuringTokenIssueStaysQuiet() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        env.calls.endpointRunning = true
        G74RemoteImageStub.replies = ["/viewer-token": .hold]
        let task = startByReference(env, handed: archiveManifest)
        try await waitUntil("viewer-token requested") { G74RemoteImageStub.requested("/viewer-token") }
        task.cancel()
        await task.value
        #expect(env.state.errorText == nil)
        #expect(env.calls.fallbacks.isEmpty, "取り消したのに内蔵ビューアへ倒れた")
        #expect(env.calls.lastReads == 0)
    }

    @Test("対: 鍵を出してもらえなかったら、今までどおり内蔵ビューアで開いて理由を出す")
    func tokenFailureStillFallsBackWithABanner() async throws {
        let env = try makeEnv(byReference: true)
        defer { env.cleanup() }
        env.calls.endpointRunning = true
        G74RemoteImageStub.replies = ["/viewer-token": .status(500)]
        await startByReference(env, handed: archiveManifest).value
        #expect(env.calls.fallbacks.count == 1)
        #expect(env.state.errorText != nil)
    }

    // MARK: - 内蔵ビューアの画像の道（runBuiltInOpen）

    @Test("内蔵: manifest の取得中に取り消す: 何も出さず、同じ本をまた開ける")
    func builtInCancelDuringManifestStaysQuiet() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/manifest": .hold]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startBuiltIn(env, handed: nil)
        try await waitUntil("manifest requested") { G74RemoteImageStub.requested("/manifest") }
        task.cancel()
        await task.value
        expectQuietBuiltIn(env)
    }

    @Test("対（内蔵）: manifest の取得が回線の切断で失敗したら、今までどおり「本を開けませんでした」")
    func builtInManifestFailureStillShowsTheBanner() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/manifest": .fail(.notConnectedToInternet)]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        await startBuiltIn(env, handed: nil).value
        #expect(env.state.errorText == String(localized: "本を開けませんでした"))
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        ViewerWindowRegistry.shared.cancelOpen(env.identity)
    }

    @Test("内蔵: 本の詳細の取得中に取り消す: 窓を開かない（present しない）")
    func builtInCancelDuringDetailDoesNotPresent() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/detail": .hold]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startBuiltIn(env, handed: archiveManifest)
        try await waitUntil("detail requested") { G74RemoteImageStub.requested("/detail") }
        task.cancel()
        await task.value
        expectQuietBuiltIn(env)
    }

    @Test("内蔵: 開く位置の書き込み中に取り消す: 窓を開かない（present しない）")
    func builtInCancelDuringProgressDoesNotPresent() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/progress": .hold]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startBuiltIn(env, handed: archiveManifest)
        try await waitUntil("progress requested") { G74RemoteImageStub.requested("/progress") }
        task.cancel()
        await task.value
        expectQuietBuiltIn(env)
    }

    // MARK: - 最終レビュー: ダウンロード済みのコピーで内蔵ビューアを開く途中（runBuiltInOpen の offline）

    private func startBuiltInOffline(_ env: Env, content: G74FakeContent) -> Task<Void, Never> {
        let state = env.state, identity = env.identity, book = imageBook
        let row = BookRow.g51Fixture(id: Self.bookID, title: "画像の本")
        return Task { @MainActor in
            await state.runBuiltInOpen(book: book, identity: identity, resumeDirect: true,
                                       handedManifest: nil, downloaded: nil, offline: (row: row, content: content))
        }
    }

    /// 別の要求を 1 本通して待つ（それより前に出た要求が記録されているはずの区切り。固定の sleep の代わり）。
    private func sentinel(_ env: Env) async throws {
        _ = try? await env.state.client.bookDetail(libraryUUID: env.state.libraryUUID, bookID: 999_999, libraryToken: nil)
        try await waitUntil("sentinel requested") { G74RemoteImageStub.requested("/books/999999/detail") }
    }

    @Test("内蔵（手元のコピー）: ページ数を数える途中で取り消すと、位置を書き込まず（/progress なし）窓も出さない")
    func builtInOfflineCancelDoesNotPostProgress() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        let content = G74FakeContent(step: .holdThenSucceed)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startBuiltInOffline(env, content: content)
        try await waitUntil("pageCount entered") { content.entered.value }
        task.cancel()
        await task.value
        try await sentinel(env)
        #expect(!G74RemoteImageStub.requested("/progress"), "取り消したのに開く位置を書き込んだ")
        expectQuietBuiltIn(env)
    }

    @Test("内蔵（手元のコピー）: 取り消した後に 0 ページが返っても「本を開けませんでした（0ページ）」を出さない")
    func builtInOfflineCancelWithZeroPagesStaysQuiet() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        let content = G74FakeContent(step: .holdThenSucceed, pages: 0)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startBuiltInOffline(env, content: content)
        try await waitUntil("pageCount entered") { content.entered.value }
        task.cancel()
        await task.value
        expectQuietBuiltIn(env)
    }

    @Test("対（内蔵・手元のコピー）: 取り消していなければ 0 ページは今までどおり「本を開けませんでした（0ページ）」")
    func builtInOfflineZeroPagesStillShowsTheBanner() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        await startBuiltInOffline(env, content: G74FakeContent(step: .succeed, pages: 0)).value
        #expect(env.state.errorText == String(localized: "本を開けませんでした（0ページ）"))
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        ViewerWindowRegistry.shared.cancelOpen(env.identity)
    }

    // MARK: - openBookByID（⌘⇧O・巻送りの開き直し）

    @Test("一覧に無い本の詳細の取得中に取り消す: 「操作が中断されました」を出さず、開かない")
    func openBookByIDCancelStaysQuiet() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/detail": .hold]
        let state = env.state
        let task = Task { @MainActor in await state.openBookByID(Self.bookID, resumeDirect: true) }
        try await waitUntil("detail requested") { G74RemoteImageStub.requested("/detail") }
        task.cancel()
        await task.value
        #expect(env.state.errorText == nil)
        #expect(env.calls.fallbacks.isEmpty)
    }

    @Test("対: 一覧に無い本の詳細の取得が回線の切断で失敗したら、今までどおり帯を出す")
    func openBookByIDFailureStillShowsTheBanner() async throws {
        let env = try makeEnv(byReference: false)
        defer { env.cleanup() }
        G74RemoteImageStub.replies = ["/detail": .fail(.notConnectedToInternet)]
        await env.state.openBookByID(Self.bookID, resumeDirect: true)
        #expect(env.state.errorText != nil)
        #expect(env.calls.fallbacks.isEmpty)
    }
}
