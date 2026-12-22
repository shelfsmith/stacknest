// SPDX-License-Identifier: MIT
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import LibraryServerAPI
import Logging
import NIOCore
import NIOEmbedded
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
