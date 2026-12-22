// SPDX-License-Identifier: MIT
import AppCore
import Darwin
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import LibraryServerAPI
import LibraryStore
import Logging
import NIOCore
import NIOEmbedded
import StackroomFormat
import StackNestTestSupport
import Synchronization
import Testing
@testable import LibraryServer

/// 接続の総数・無通信の時間・ライブ同期の数の上限。実際の口（空きポート）と生のソケットで見る。
@Suite("Connection limits")
struct ConnectionLimitTests {
    private static let events = "/api/v1/events"
    private static let info = "/api/v1/server/info"

    private func makeCore(_ lib: ServedLibrary, _ limits: RequestLimits) -> LibraryServerCore {
        LibraryServerCore(config: .init(port: 0, token: "tk", editToken: "ed"),
                          dataSource: StaticLibraryDataSource(libraries: [lib]),
                          loadControl: RequestLoadControl(limits: limits))
    }

    /// `core` のアプリを空きポートで動かし、`body` に口の番号を渡す。
    /// `test(.live)` は設定を作り直すときに接続の総数の上限を落とすので使わない。
    private func serving(_ core: LibraryServerCore, _ body: @Sendable (Int) async throws -> Void) async throws {
        let (ports, port) = AsyncStream<Int>.makeStream()
        let app = ObservedApplication(base: core.buildApplication(), port: port)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { port.finish() }
                try await app.runService(gracefulShutdownSignals: [])
            }
            defer { group.cancelAll() }
            var iterator = ports.makeAsyncIterator()
            try await body(try #require(await iterator.next()))
        }
    }

    // MARK: - 無通信

    /// つないだだけの接続と、見出しを途中で止めた接続は閉じる。
    @Test func idleConnectionIsClosed() async throws {
        let fx = try TestLibraryFixture(name: "CL-IDLE", bookCount: 0); defer { fx.cleanup() }
        var limits = RequestLimits()
        limits.idleTimeout = .milliseconds(300)
        try await serving(makeCore(fx.servedLibrary(), limits)) { port in
            let silent = try RawClient(port: port), partial = try RawClient(port: port)
            defer { silent.close(); partial.close() }
            try await partial.sendText("GET \(Self.info) HTTP/1.1\r\nHost: loc")
            #expect(try await silent.drain().closed)
            #expect(try await partial.drain().closed)
        }
    }

    /// ライブ同期は、無通信の時間を過ぎても閉じない。
    @Test func eventStreamOutlivesTheIdleTimeout() async throws {
        let fx = try TestLibraryFixture(name: "CL-LIVE", bookCount: 0); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        var limits = RequestLimits()
        limits.idleTimeout = .seconds(2)
        let core = makeCore(lib, limits)
        try await serving(core) { port in
            let live = try RawClient(port: port, requesting: Self.events)
            defer { live.close() }
            #expect(try await live.readHead().status == 200)
            // An idle connection opened later is the clock: once it is closed, the stream has passed its timeout too.
            let idle = try RawClient(port: port)
            defer { idle.close() }
            #expect(try await idle.drain().closed)
            await core.eventHub.publish(.settingsChanged(library: lib.uuid))
            #expect(try await live.readUntil("settingsChanged"))
        }
    }

    // MARK: - 接続の総数

    @Test func connectionsBeyondTheLimitWait() async throws {
        let fx = try TestLibraryFixture(name: "CL-MAX", bookCount: 0); defer { fx.cleanup() }
        var limits = RequestLimits()
        limits.maxConnections = 2
        try await serving(makeCore(fx.servedLibrary(), limits)) { port in
            // One at a time: the listener may accept several waiting connections at once.
            let first = try RawClient(port: port)
            defer { first.close() }
            try await first.request(Self.info)
            let second = try RawClient(port: port)
            defer { second.close() }
            try await second.request(Self.info)

            let third = try RawClient(port: port)
            defer { third.close() }
            try await third.send(Self.info)
            #expect(try await third.staysSilent(milliseconds: 500))
            first.close()
            #expect(try await third.readHead().status == 200)
        }
    }

    // MARK: - ライブ同期の数

    @Test func eventStreamLimitPerPrincipal() async throws {
        let fx = try TestLibraryFixture(name: "CL-SSE", bookCount: 0); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        var limits = RequestLimits()
        limits.eventStreamsPerPrincipal = 2
        let core = makeCore(lib, limits)
        let retryAfter = String(limits.retryAfterSeconds)
        try await serving(core) { port in
            let first = try RawClient(port: port), second = try RawClient(port: port)
            let third = try RawClient(port: port), other = try RawClient(port: port)
            defer { for client in [first, second, third, other] { client.close() } }
            try await first.request(Self.events)
            try await second.request(Self.events)

            try await third.send(Self.events)
            let refused = try await third.readHead()
            #expect(refused.status == 503)
            #expect(refused.headers["retry-after"] == retryAfter)
            #expect(try await third.readUntil("\"busy\""))
            try await other.send(Self.events, token: "ed")
            #expect(try await other.readHead().status == 200)

            // The server notices a closed connection when it next writes to it, so keep events coming.
            first.close()
            #expect(try await eventually {
                await core.eventHub.publish(.settingsChanged(library: lib.uuid))
                let again = try RawClient(port: port)
                defer { again.close() }
                try await again.send(Self.events)
                return try await again.readHead().status == 200
            })
        }
    }

    /// 応答を書かないまま捨てても、書いている途中で失敗しても、数が戻る。
    @Test(arguments: ["never written", "write failed"])
    func eventStreamIsReleased(ending: String) async throws {
        let fx = try TestLibraryFixture(name: "CL-DROP", bookCount: 0); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        var limits = RequestLimits()
        limits.eventStreamsPerPrincipal = 1
        let core = makeCore(lib, limits)
        do {
            let response = try await openEvents(core)
            #expect(response.status == .ok)
            #expect(try await openEvents(core).status == .serviceUnavailable)
            if ending == "write failed" {
                // Events published before the body starts are kept and sent first.
                await core.eventHub.publish(.settingsChanged(library: lib.uuid))
                await core.eventHub.publish(.structureChanged(library: lib.uuid))
                let writer = CollectingWriter(failAfter: 1)
                await #expect(throws: CollectingWriter.Failed.self) { try await response.body.write(writer) }
                let chunks = writer.log.withLock { $0.chunks }
                #expect(chunks.count == 1)
                #expect(chunks.first?.contains("settingsChanged") == true)
            }
        }
        #expect(try await eventually { try await openEvents(core).status == .ok })
    }

    /// 鍵を取り消すと、開いているライブ同期が終わり、数が戻る。取り消すまでは終わらない。
    @Test func revokedGrantEndsTheStream() async throws {
        let fx = try TestLibraryFixture(name: "CL-REVOKE", bookCount: 0); defer { fx.cleanup() }
        let grant = Grant(id: "g", label: "g", token: "tk", tier: .read, scope: .all,
                          createdAt: Date(timeIntervalSince1970: 0))
        let grants = GrantList([grant])
        var limits = RequestLimits()
        limits.eventStreamsPerPrincipal = 1
        var core = LibraryServerCore(config: .init(port: 0, token: "unused", grantsProvider: { grants.current }),
                                     dataSource: StaticLibraryDataSource(libraries: [fx.servedLibrary()]),
                                     loadControl: RequestLoadControl(limits: limits))
        core.eventHeartbeat = .milliseconds(20)
        do {
            let response = try await openEvents(core)
            #expect(response.status == .ok)
            #expect(try await openEvents(core).status == .serviceUnavailable)
            let writer = CollectingWriter()
            let body = Task { try await response.body.write(writer) }
            // Each heartbeat checks the grant before it writes, so a few of them mean a valid grant keeps the stream.
            // In a full run the tasks can wait tens of seconds for their turn, so every limit here is long.
            #expect(try await eventually(within: .seconds(120)) { writer.log.withLock { $0.chunks.count } >= 3 })
            #expect(writer.log.withLock { !$0.finished })
            grants.current = []
            // A stream that does not end would hang the test, so stop it at the latest here.
            let watchdog = Task { try await Task.sleep(for: .seconds(120)); body.cancel() }
            defer { watchdog.cancel() }
            try await body.value
            #expect(!body.isCancelled)
            #expect(writer.log.withLock { $0.finished })
        }
        // The same grant again, so that it is counted as the same principal.
        grants.current = [grant]
        #expect(try await eventually(within: .seconds(120)) { try await openEvents(core).status == .ok })
    }

    // MARK: - 受け取らない相手

    /// 位置ごとに違う中身。区切りの抜け・重なり・入れ替わりが見える。
    private static let largeData = (0..<UInt64(4 * 1_024 * 1_024)).map { $0 }.withUnsafeBytes { Data($0) }

    /// 縮めない表紙は、読んだものがそのまま 1 つの本体になる。`data`（既定は大きいもの）を置き、その道を返す。
    private func placeCover(_ lib: ServedLibrary, _ data: Data = Self.largeData) throws -> String {
        let url = coverURL(bundleURL: lib.bundleURL, bookID: 1)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return "/api/v1/libraries/\(lib.uuid)/books/1/cover"
    }

    /// 送り残しの時限だけを短くした上限。無通信の時間では閉じない。
    private func stallLimits(_ timeout: Duration) -> RequestLimits {
        var limits = RequestLimits()
        limits.writeStallTimeout = timeout
        limits.idleTimeout = .seconds(600)
        return limits
    }

    @Test func unreadResponseIsClosed() async throws {
        let fx = try TestLibraryFixture(name: "CL-UNREAD", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary(), cover = try placeCover(lib)
        try await serving(makeCore(lib, stallLimits(.milliseconds(300)))) { port in
            let client = try RawClient(port: port)
            defer { client.close() }
            try await client.request(cover)
            try await Task.sleep(for: .seconds(1))
            let end = try await client.drain()
            #expect(end.closed)
            #expect(end.bytes < (try #require(client.contentLength)))
        }
    }

    /// 受け取られない応答の後ろに `/file` が続けて並んでも、閉じて、開いた記述子を残さない。
    @Test func pipelinedRequestBehindAnUnreadResponseIsClosed() async throws {
        let fx = try TestLibraryFixture(name: "CL-PIPE", bookCount: 1); defer { fx.cleanup() }
        let url = fx.outsideDirectory.appendingPathComponent("small.mp4")
        let size = 100 * 1_024
        try Data(count: size).write(to: url)
        let id = try fx.db.insertBookReturningID(BookRecord(id: 0, title: "small", path: url.path, dateAdded: Date()))
        let lib = fx.servedLibrary()
        // Written at once, so the next request starts while this response is still waiting to be sent.
        let cover = try placeCover(lib, Data(count: size))
        let identity = try FileIdentity(url)
        // More than the sending and the receiving socket can hold together, at the largest size the system allows.
        let fileCount = 3 * (try largestSocketBuffer()) / size
        var limits = stallLimits(.seconds(6))
        limits.maxConnections = 1
        try await serving(makeCore(lib, limits)) { port in
            let client = try RawClient(port: port)
            defer { client.close() }
            // At some point a file, already open, waits behind unsent bytes.
            try await client.send(cover)
            for _ in 0..<fileCount {
                try await client.send("/api/v1/libraries/\(lib.uuid)/books/\(id)/file")
            }
            // Files that still get through are open only for a moment, so look for one that stays open.
            var seen = 0
            #expect(try await eventually {
                seen = OpenDescriptors.count(for: identity) == 1 ? seen + 1 : 0
                return seen == 10
            })
            // Reading from the client would let the server go on, so watch for the close from outside:
            // another connection is served only once this one is gone.
            let next = try RawClient(port: port)
            defer { next.close() }
            try await next.send(Self.info)
            #expect(try await eventually(within: .seconds(60)) { try await !next.staysSilent(milliseconds: 100) })
            #expect(try await OpenDescriptors.areGone(for: identity))
            #expect(try await client.drain().closed)
        }
    }

    /// 大きい応答をゆっくり受け取る相手は、無通信の時間と送り残しの時限のどちらより長くかかっても閉じない。
    /// 受け取り終えて静かになれば、無通信の時間で閉じる。
    @Test func slowReceiverOfALargeResponseIsNotClosed() async throws {
        let fx = try TestLibraryFixture(name: "CL-SLOW", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary(), cover = try placeCover(lib)
        var limits = stallLimits(.seconds(3))
        limits.idleTimeout = .seconds(2)
        try await serving(makeCore(lib, limits)) { port in
            let client = try RawClient(port: port, requesting: cover)
            defer { client.close() }
            let head = try await client.readHead()
            let size = Self.largeData.count
            #expect(head.status == 200)
            #expect(client.contentLength == size)
            #expect(head.headers["transfer-encoding"] == nil)
            var received = Data()
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .seconds(6) {
                received += try await client.readBody(upTo: 256 * 1_024)
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(received.count < size)
            received += try await client.readBody(upTo: size - received.count)
            let isSame = received == Self.largeData
            #expect(isSame, "received \(received.count) bytes")
            #expect(try await client.drain() == (0, true))
        }
    }

    /// 通知の無いライブ同期は、送り残しが無いので閉じない。
    @Test func quietEventStreamIsNotClosed() async throws {
        let fx = try TestLibraryFixture(name: "CL-QUIET", bookCount: 0); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        var quiet = makeCore(lib, stallLimits(.milliseconds(300)))
        quiet.eventHeartbeat = .seconds(600)
        let core = quiet
        try await serving(core) { port in
            let live = try RawClient(port: port)
            defer { live.close() }
            try await live.request(Self.events)
            // No heartbeat comes either, so nothing is written meanwhile.
            #expect(try await live.staysSilent(milliseconds: 1_500))
            await core.eventHub.publish(.settingsChanged(library: lib.uuid))
            #expect(try await live.readUntil("settingsChanged"))
        }
    }

    // MARK: - 大きい本体の区切り

    /// 大きい本体は区切って書き、見出しは変えない。小さい本体はそのまま 1 回で書く。
    @Test func largeBodiesAreWrittenInChunks() async throws {
        let fx = try TestLibraryFixture(name: "CL-CHUNK", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary(), cover = try placeCover(lib)
        var limits = RequestLimits()
        limits.fileChunkBytes = 1_000
        let core = makeCore(lib, limits)
        for (size, expected) in [(999, [999]), (1_000, [1_000]), (1_001, [1_000, 1]), (2_500, [1_000, 1_000, 500])] {
            let text = String((0..<size).map { Character(UnicodeScalar(UInt8(97 + $0 % 23))) })
            try Data(text.utf8).write(to: coverURL(bundleURL: lib.bundleURL, bookID: 1))
            let response = try await respond(core, cover)
            #expect(response.status == .ok)
            #expect(response.headers[.contentLength] == String(size))
            #expect(response.body.contentLength == size)
            let etag = try #require(response.headers[.eTag])
            let writer = CollectingWriter()
            try await response.body.write(writer)
            let (chunks, finished) = writer.log.withLock { $0 }
            #expect(chunks.map(\.utf8.count) == expected)
            #expect(chunks.joined() == text)
            #expect(finished)

            let unchanged = try await respond(core, cover, headers: [.ifNoneMatch: etag])
            #expect(unchanged.status == .notModified)
            #expect(unchanged.body.contentLength == 0)
        }
    }

    /// 静的なファイルの HEAD は、大きさだけを伝えて本体を付けない。
    @Test func headOfALargeAssetHasNoBody() async throws {
        let fx = try TestLibraryFixture(name: "CL-HEAD", bookCount: 0); defer { fx.cleanup() }
        var limits = RequestLimits()
        limits.fileChunkBytes = 100
        let core = makeCore(fx.servedLibrary(), limits)
        let get = try await respond(core, "/app.js"), head = try await respond(core, "/app.js", method: .head)
        #expect(head.status == .ok)
        #expect(head.headers[.contentLength] == get.headers[.contentLength])
        #expect(head.body.contentLength == 0)
        let writer = CollectingWriter()
        try await head.body.write(writer)
        #expect(writer.log.withLock { $0.chunks.isEmpty && $0.finished })
    }

    // MARK: - 送り待ちのあふれ

    /// まとめて編集した分の通知は、書き手が進まない間に続けて出ても全部届き、流れも終わらない。
    @Test func burstOfEditsKeepsTheStream() async throws {
        let fx = try TestLibraryFixture(name: "CL-BURST", bookCount: 0); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        var core = makeCore(lib, RequestLimits())
        core.eventHeartbeat = .seconds(600)
        let writer = HeldWriter()
        let response = try await openEvents(core)
        // The first half waits in the subscription, the second behind the held writer.
        for id in 1...100 { await core.eventHub.publish(.bookChanged(library: lib.uuid, bookID: id)) }
        let body = Task { try await response.body.write(writer) }
        defer { body.cancel() }
        #expect(try await eventually { writer.isHolding })
        for id in 101...200 { await core.eventHub.publish(.bookChanged(library: lib.uuid, bookID: id)) }
        writer.release()
        #expect(try await eventually { writer.log.withLock { $0.chunks.count } == 200 })
        await core.eventHub.publish(.settingsChanged(library: lib.uuid))
        #expect(try await eventually { writer.log.withLock { $0.chunks.last?.contains("settingsChanged") == true } })
        #expect(writer.log.withLock { !$0.finished })
    }

    /// 書き手が止まっている間に送り待ちがあふれたら、溜めた分を送って流れが終わり、数が戻る。
    @Test(arguments: ["event", "heartbeat"])
    func overflowEndsTheStream(cause: String) async throws {
        let fx = try TestLibraryFixture(name: "CL-OVER", bookCount: 0); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        var limits = RequestLimits()
        limits.eventStreamsPerPrincipal = 1
        // Heartbeats can come much later than asked on a busy machine, so a few must be enough.
        limits.eventBuffer = 4
        var core = makeCore(lib, limits)
        core.eventHeartbeat = cause == "heartbeat" ? .milliseconds(20) : .seconds(600)
        let writer = HeldWriter()
        // The writer holds the first one. Of the rest, one buffer fits behind the writer, one in the subscription,
        // and one can be on its way between them, so the last one never fits, however the tasks take turns.
        let published = [LiveEvent.settingsChanged(library: lib.uuid)]
            + (1...(2 * limits.eventBuffer + 2)).map { .bookChanged(library: lib.uuid, bookID: $0) }
        do {
            let response = try await openEvents(core)
            #expect(try await openEvents(core).status == .serviceUnavailable)
            let body = Task { try await response.body.write(writer) }
            // A stream that does not end would hang the test, so stop it at the latest here.
            let watchdog = Task { try await Task.sleep(for: .seconds(20)); body.cancel() }
            defer { watchdog.cancel() }
            if cause == "event" {
                await core.eventHub.publish(published[0])
                #expect(try await eventually { writer.isHolding })
                for event in published.dropFirst() { await core.eventHub.publish(event) }
            } else {
                #expect(try await eventually { writer.isHolding })
                try await Task.sleep(for: .seconds(3))
            }
            writer.release()
            try await body.value
            #expect(!body.isCancelled)
        }
        let (chunks, finished) = writer.log.withLock { $0 }
        #expect(finished)
        if cause == "event" {
            // How many get through depends on which buffer overflowed first, but nothing before the end is missing.
            #expect(chunks.count >= 1 + limits.eventBuffer)
            #expect(chunks.count < published.count)
            #expect(chunks == published.prefix(chunks.count).map { $0.sseFrame() })
        } else {
            #expect(chunks.count == 1 + limits.eventBuffer)
        }
        #expect(try await eventually { try await openEvents(core).status == .ok })
    }

    // MARK: - 部品

    /// `/events` を頼む。返る応答の本体は、まだ始まっていない。
    private func openEvents(_ core: LibraryServerCore) async throws -> Response {
        try await respond(core, Self.events)
    }

    /// 接続を通さずに頼む。
    private func respond(_ core: LibraryServerCore, _ path: String, method: HTTPRequest.Method = .get,
                         headers: HTTPFields = [:]) async throws -> Response {
        var headers = headers
        headers[.authorization] = "Bearer tk"
        let context = LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(), logger: Logger(label: "requests")))
        let head = HTTPRequest(method: method, scheme: "http", authority: "localhost", path: path,
                               headerFields: headers)
        return try await core.buildRouter().buildResponder()
            .respond(to: Request(head: head, body: .init(buffer: ByteBuffer())), context: context)
    }

    /// ソケットの送り・受けのバッファ 1 つに、システムが許す最大の大きさ。
    private func largestSocketBuffer() throws -> Int {
        var value: Int32 = 0
        var length = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.ipc.maxsockbuf", &value, &length, nil, 0) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return Int(value)
    }

    /// 期限までに `condition` が成り立てば true。
    private func eventually(within limit: Duration = .seconds(20),
                            _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// 動いている間に入れ替えられる鍵の一覧。
private final class GrantList: Sendable {
    private let grants: Mutex<[Grant]>

    init(_ grants: [Grant]) { self.grants = Mutex(grants) }

    var current: [Grant] {
        get { grants.withLock { $0 } }
        set { grants.withLock { $0 = newValue } }
    }
}

/// 元のアプリの設定をそのまま使い、開いた口の番号だけを知らせる。
private struct ObservedApplication<Base: ApplicationProtocol>: ApplicationProtocol {
    let base: Base
    let port: AsyncStream<Int>.Continuation

    var responder: Base.Responder { get async throws { try await base.responder } }
    var server: HTTPServerBuilder { base.server }
    var configuration: ApplicationConfiguration { base.configuration }
    var logger: Logger { base.logger }

    @Sendable func onServerRunning(_ channel: any Channel) async {
        if let number = channel.localAddress?.port { port.yield(number) }
    }
}
