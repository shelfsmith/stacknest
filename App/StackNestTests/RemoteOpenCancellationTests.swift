// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import EPUBAdapter
import LibraryServerAPI
import RemoteClient
@testable import StackNest

/// G74 Task 2: リモートの EPUB を開く試験用の URLProtocol。道（`/file`・`/detail` など）ごとに、
/// 返す・止めておく・失敗させるを選ぶ。止めた要求は取り消されるまで応答しない（固定の sleep は使わない）。
/// 記録は URLSession のスレッドと main の両方から触るので `NSLock` で包む。
final class G74RemoteOpenStub: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case data(Data)
        case hold
        case fail(URLError.Code)
        case status(Int)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedReplies: [String: Reply] = [:]
    nonisolated(unsafe) private static var storedPaths: [String] = []

    /// 道の末尾（`/file`・`/detail`）→ 応答。無い道は 200 `{}`。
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

/// G74 Task 2: リモートの EPUB を開く途中で取り消したら、何も出さない（エラーの帯・窓・外部ビューアなし）。
/// 「開き中」の登録は外す（同じ本をもう一度開ける）。取り消しでない失敗は今までどおり「本を開けませんでした」。
/// 入口は `openInBuiltInViewer` の Task の中身を切り出した `runBuiltInOpen`（試験が自前の Task で包んで取り消す）。
@MainActor
@Suite("G74: リモートの EPUB を開く途中の取り消し", .serialized)
struct RemoteOpenCancellationTests {
    /// 外部ビューアへ渡そうとした回数（`openRemote` の最初の問い合わせと、最後に開いた本の記録）。
    final class HandoffCalls { var endpointChecks = 0; var lastReads = 0 }

    struct Env {
        let state: RemoteLibraryState
        let identity: ViewerIdentity
        let calls: HandoffCalls
        let temp: TemporaryDefaults
        let base: URL
        func cleanup() {
            temp.remove()
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func makeEnv() throws -> Env {
        G74RemoteOpenStub.reset()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("g74-remote-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let temp = TemporaryDefaults("g74-remote-open")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [G74RemoteOpenStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let serverID = UUID()
        let libraryUUID = "LIB-\(UUID().uuidString)"
        let s = RemoteLibraryState(
            client: client, serverID: serverID, libraryUUID: libraryUUID,
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: .temporary())
        s.remoteEPUBCache = RemoteEPUBCache(baseDirectory: base.appendingPathComponent("remote-epub"))
        let calls = HandoffCalls()
        s.viewerSettings = ViewerSettings(defaults: temp.defaults)
        s.viewerHandoff = ExternalViewerHandoff(
            tokens: ViewerTokenStore(defaults: temp.defaults),
            references: BookReferenceStore(baseDirectory: base.appendingPathComponent("AppSupport")),
            localPort: { 4321 },
            isLocalEndpointRunning: { calls.endpointChecks += 1; return false },
            recordLastRead: { _ in calls.lastReads += 1 },
            now: { Date() },
            relays: ViewerRelayRegistry(),
            relaysRemoteBooks: true,
            sleep: { _ in throw CancellationError() },
            useRecheckInterval: .seconds(5),
            useRecheckLimit: .zero,
            confirmedViewers: ConfirmedViewerStore(defaults: temp.defaults),
            startRelayPrefetch: { _, _ in })
        let identity = ViewerIdentity.remote(serverID: serverID.uuidString, libraryUUID: libraryUUID, bookID: Self.bookID)
        return Env(state: s, identity: identity, calls: calls, temp: temp, base: base)
    }

    static let bookID = 74

    private var epubBook: BookListItemDTO {
        BookListItemDTO(
            id: Self.bookID, title: "テキストの本", author: nil, series: nil, volume: nil,
            rating: 0, unseen: true, bookType: 0, pages: 1, lastPage: 0,
            lastReadAt: nil, dateAdded: Date(), hasCover: false, coverVersion: nil,
            filename: "book.epub")
    }

    /// テキスト EPUB の manifest（預かりとして渡し、manifest の取得は通さない）。
    private var textManifest: ManifestDTO {
        ManifestDTO(pageCount: 1, direction: "rtl", format: "epub", etag: "e-\(UUID().uuidString)")
    }

    /// 切り出した開く処理を、試験の Task で包んで走らせる（取り消せるように）。
    private func startOpen(_ env: Env) -> Task<Void, Never> {
        let state = env.state, identity = env.identity, book = epubBook, manifest = textManifest
        return Task { @MainActor in
            await state.runBuiltInOpen(book: book, identity: identity, resumeDirect: true,
                                       handedManifest: manifest, downloaded: nil, offline: nil)
        }
    }

    /// 取り消した後: エラーの帯なし・窓なし（開き中の登録も外れている）・外部ビューアへ渡していない・同じ本をまた開ける。
    /// 外部ビューアの数え（`endpointChecks`・`lastReads`・`/viewer-token`）は、内蔵の開く処理が取り消しの後に
    /// 外部ビューアへ逃がす経路を持たないことの番人（今は経路が無いので 0 のはず。足されたら落ちる）。
    private func expectQuietAfterCancel(_ env: Env) {
        #expect(env.state.errorText == nil)
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false)
        #expect(env.calls.endpointChecks == 0)
        #expect(env.calls.lastReads == 0)
        #expect(!G74RemoteOpenStub.requested("/viewer-token"))
        // 「開き中」を残していれば false（アプリを起動し直すまで開けない）。
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        ViewerWindowRegistry.shared.cancelOpen(env.identity)
    }

    @Test("本体のダウンロード中に取り消す: 何も出さず、同じ本をまた開ける")
    func cancelDuringDownloadStaysQuiet() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteOpenStub.replies = ["/file": .hold]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startOpen(env)
        try await waitUntil("download started") { G74RemoteOpenStub.requested("/file") }
        task.cancel()
        await task.value
        expectQuietAfterCancel(env)
    }

    @Test("対: 本体のダウンロードが回線の切断で失敗したら、今までどおり「本を開けませんでした」")
    func offlineDownloadStillFails() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteOpenStub.replies = ["/file": .fail(.notConnectedToInternet)]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startOpen(env)
        await task.value
        #expect(env.state.errorText == String(localized: "本を開けませんでした（電子書籍の取得に失敗）"))
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false)
        #expect(env.calls.endpointChecks == 0)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        ViewerWindowRegistry.shared.cancelOpen(env.identity)
    }

    @Test("対: 本体のダウンロードがサーバの障害（500）で失敗したら、今までどおり「本を開けませんでした」")
    func serverErrorDownloadStillFails() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        G74RemoteOpenStub.replies = ["/file": .status(500)]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startOpen(env)
        await task.value
        #expect(env.state.errorText == String(localized: "本を開けませんでした（電子書籍の取得に失敗）"))
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        ViewerWindowRegistry.shared.cancelOpen(env.identity)
    }

    @Test("本の詳細の取得中に取り消す: 窓を開かず、何も出さない")
    func cancelDuringDetailStaysQuiet() async throws {
        let renderer = EPUBAdapter.renderer
        try #require(renderer != nil, "テストホストが EPUB の renderer を登録していない")
        let env = try makeEnv()
        defer { env.cleanup() }
        let epub = try Self.makeMinimalEPUB(in: env.base)
        G74RemoteOpenStub.replies = ["/file": .data(try Data(contentsOf: epub)), "/detail": .hold]
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let task = startOpen(env)
        try await waitUntil("detail requested") { G74RemoteOpenStub.requested("/detail") }
        task.cancel()
        await task.value
        expectQuietAfterCancel(env)
    }

    @Test("用意の段で詳細の取得中に取り消すと CancellationError を投げる")
    func prepareThrowsCancellationDuringDetail() async throws {
        try #require(EPUBAdapter.renderer != nil, "テストホストが EPUB の renderer を登録していない")
        let env = try makeEnv()
        defer { env.cleanup() }
        let epub = try Self.makeMinimalEPUB(in: env.base)
        G74RemoteOpenStub.replies = ["/detail": .hold]
        let state = env.state, book = epubBook
        let task = Task { @MainActor () -> Result<Void, any Error> in
            do {
                let prepared = try await state.prepareRemoteEPUBReader(
                    book: book, initial: nil, version: nil, localFile: epub)
                prepared.reader.tearDown()
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        try await waitUntil("detail requested") { G74RemoteOpenStub.requested("/detail") }
        task.cancel()
        let result = await task.value
        guard case .failure(let error) = result else {
            Issue.record("取り消したのに用意が終わった")
            return
        }
        #expect(error is CancellationError)
    }

    @Test("対: 詳細の取得が失敗しただけなら、一覧の値で用意を続ける（今までどおり）")
    func detailFailureStillPrepares() async throws {
        try #require(EPUBAdapter.renderer != nil, "テストホストが EPUB の renderer を登録していない")
        let env = try makeEnv()
        defer { env.cleanup() }
        let epub = try Self.makeMinimalEPUB(in: env.base)
        G74RemoteOpenStub.replies = ["/detail": .fail(.notConnectedToInternet)]
        let prepared = try await env.state.prepareRemoteEPUBReader(
            book: epubBook, initial: nil, version: nil, localFile: epub)
        defer { prepared.reader.tearDown() }
        #expect(prepared.book.title == "テキストの本")
        #expect(env.state.errorText == nil)
    }

    /// 最小のテキスト EPUB を `/usr/bin/zip` で作る（`EPUBReaderKeyForwardingTests` と同じ形）。
    static func makeMinimalEPUB(in dir: URL) throws -> URL {
        let work = dir.appendingPathComponent("src-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: work.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try fm.createDirectory(at: work.appendingPathComponent("OEBPS"), withIntermediateDirectories: true)
        try "application/epub+zip".write(to: work.appendingPathComponent("mimetype"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
        """.write(to: work.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">urn:uuid:g74-cancel</dc:identifier><dc:title>cancel</dc:title><dc:language>ja</dc:language></metadata><manifest><item id="p1" href="p1.xhtml" media-type="application/xhtml+xml"/><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest><spine page-progression-direction="rtl"><itemref idref="p1"/></spine></package>
        """.write(to: work.appendingPathComponent("OEBPS/content.opf"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>p1</title></head><body><p>本文</p></body></html>
        """.write(to: work.appendingPathComponent("OEBPS/p1.xhtml"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>nav</title></head><body><nav epub:type="toc"><ol><li><a href="p1.xhtml">p1</a></li></ol></nav></body></html>
        """.write(to: work.appendingPathComponent("OEBPS/nav.xhtml"), atomically: true, encoding: .utf8)
        let out = dir.appendingPathComponent("book-\(UUID().uuidString).epub")
        try run("/usr/bin/zip", ["-X", "-0", out.path, "mimetype"], cwd: work)
        try run("/usr/bin/zip", ["-X", "-r", "-9", "-D", out.path, "META-INF", "OEBPS"], cwd: work)
        return out
    }

    private static func run(_ exe: String, _ args: [String], cwd: URL) throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        p.currentDirectoryURL = cwd; p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw NSError(domain: "zip", code: Int(p.terminationStatus)) }
    }
}
