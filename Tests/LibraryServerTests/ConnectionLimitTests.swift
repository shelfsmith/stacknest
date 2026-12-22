// SPDX-License-Identifier: MIT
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
            let live = try RawClient(port: port)
            defer { live.close() }
            try await live.request(Self.events)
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

    // MARK: - 受け取らない相手

    /// 縮めない表紙は、読んだものがそのまま 1 回で書かれる。大きいものを置き、その道を返す。
    private func largeCover(_ lib: ServedLibrary) throws -> String {
        let url = coverURL(bundleURL: lib.bundleURL, bookID: 1)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 32 * 1_024 * 1_024).write(to: url)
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
        let lib = fx.servedLibrary(), cover = try largeCover(lib)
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

    /// 前の応答が詰まったまま次の `/file` が来ても、閉じて、開いた記述子を残さない。
    @Test func pipelinedRequestBehindAnUnreadResponseIsClosed() async throws {
        let fx = try TestLibraryFixture(name: "CL-PIPE", bookCount: 1); defer { fx.cleanup() }
        let url = fx.outsideDirectory.appendingPathComponent("big.mp4")
        try Data(count: 1_024 * 1_024).write(to: url)
        let id = try fx.db.insertBookReturningID(BookRecord(id: 0, title: "big", path: url.path, dateAdded: Date()))
        let lib = fx.servedLibrary()
        let cover = try largeCover(lib)
        let identity = try FileIdentity(url)
        try await serving(makeCore(lib, stallLimits(.seconds(4)))) { port in
            let client = try RawClient(port: port)
            defer { client.close() }
            try await client.request(cover)
            try await client.send("/api/v1/libraries/\(lib.uuid)/books/\(id)/file")
            #expect(try await eventually { OpenDescriptors.count(for: identity) == 1 })
            #expect(try await OpenDescriptors.areGone(for: identity))
            #expect(try await client.drain().closed)
        }
    }

    /// 1 回で書かれた大きい応答は、送り終わるまで書き込み可に戻らない。それでも、進んでいる間は閉じない。
    @Test func slowReceiverOfALargeResponseIsNotClosed() async throws {
        let fx = try TestLibraryFixture(name: "CL-SLOW", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary(), cover = try largeCover(lib)
        try await serving(makeCore(lib, stallLimits(.seconds(3)))) { port in
            let client = try RawClient(port: port)
            defer { client.close() }
            try await client.request(cover)
            let size = try #require(client.contentLength)
            var received = 0
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .seconds(6) {
                received += try await client.readBody(upTo: 256 * 1_024).count
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(received < size)
            received += try await client.readBody(upTo: size - received).count
            #expect(received == size)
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

    // MARK: - 送り待ちのあふれ

    /// 書き手が止まっている間に送り待ちがあふれたら、溜めた分を送って流れが終わり、数が戻る。
    @Test(arguments: ["event", "heartbeat"])
    func overflowEndsTheStream(cause: String) async throws {
        let fx = try TestLibraryFixture(name: "CL-OVER", bookCount: 0); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        var limits = RequestLimits()
        limits.eventStreamsPerPrincipal = 1
        // Heartbeats can come much later than asked on a busy machine, so a few must be enough.
        if cause == "heartbeat" { limits.eventBuffer = 4 }
        var core = makeCore(lib, limits)
        core.eventHeartbeat = cause == "heartbeat" ? .milliseconds(20) : .seconds(600)
        let writer = HeldWriter()
        do {
            let response = try await openEvents(core)
            #expect(try await openEvents(core).status == .serviceUnavailable)
            let body = Task { try await response.body.write(writer) }
            // A stream that does not end would hang the test, so stop it at the latest here.
            let watchdog = Task { try await Task.sleep(for: .seconds(20)); body.cancel() }
            defer { watchdog.cancel() }
            if cause == "event" {
                // The writer holds the first frame; the rest fill the buffer, and the last one does not fit.
                await core.eventHub.publish(.settingsChanged(library: lib.uuid))
                #expect(try await eventually { writer.isHolding })
                for id in 1...(limits.eventBuffer + 1) {
                    await core.eventHub.publish(id % 2 == 0 ? .settingsChanged(library: lib.uuid)
                                                            : .bookChanged(library: lib.uuid, bookID: id))
                    try await Task.sleep(for: .milliseconds(2))
                }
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
        #expect(chunks.count == 1 + limits.eventBuffer)
        if cause == "event" {
            #expect(chunks.last?.contains("settingsChanged") == true)
            #expect(chunks.dropLast().last?.contains("bookChanged") == true)
        }
        #expect(try await eventually { try await openEvents(core).status == .ok })
    }

    // MARK: - 部品

    /// 接続を通さずに `/events` を頼む。返る応答の本体は、まだ始まっていない。
    private func openEvents(_ core: LibraryServerCore) async throws -> Response {
        let context = LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(), logger: Logger(label: "events")))
        let head = HTTPRequest(method: .get, scheme: "http", authority: "localhost", path: Self.events,
                               headerFields: [.authorization: "Bearer tk"])
        return try await core.buildRouter().buildResponder()
            .respond(to: Request(head: head, body: .init(buffer: ByteBuffer())), context: context)
    }

    /// 期限までに `condition` が成り立てば true。
    private func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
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
