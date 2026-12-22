// SPDX-License-Identifier: MIT
import AppCore
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import Logging
import NIOEmbedded
import StackNestTestSupport
import Testing
@testable import LibraryServer

/// 一覧・列・棚の読み出しは、書庫ごとの順番待ちを通る。枠は試験の側で握り、実時間では待たない。
@Suite("Searches wait their turn per library", .timeLimit(.minutes(1)))
struct SearchQueueEndpointTests {
    private static let readHeaders: HTTPFields = [.authorization: "Bearer R", .acceptLanguage: "en"]

    private func makeCore(_ libs: [ServedLibrary], loadControl: RequestLoadControl?) -> LibraryServerCore {
        LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W"),
                          dataSource: StaticLibraryDataSource(libraries: libs), loadControl: loadControl)
    }

    private func makeLoadControl(maxWait: Duration) -> RequestLoadControl {
        var limits = RequestLimits()
        limits.maxWait = maxWait
        return RequestLoadControl(limits: limits)
    }

    private func makeContext() -> LibraryRequestContext {
        LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(), logger: Logger(label: "search-queue")))
    }

    private func searchURIs(_ uuid: String) -> [String] {
        ["books", "facets/genre", "shelves"].map { "/api/v1/libraries/\(uuid)/\($0)" }
    }

    /// `lane` の枠を握ったまま `body` を走らせる。
    private func holdingSlot<T: Sendable>(_ control: RequestLoadControl, lane: String,
                                          _ body: (_ release: @Sendable () async -> Void) async throws -> T) async throws -> T {
        let held = AsyncGate()
        let released = AsyncGate()
        let holder = Task {
            try await control.searches.withSlot(lane: lane, principal: "holder", deadline: .now) {
                await held.open()
                await released.wait()
            }
        }
        await held.wait()
        do {
            let value = try await body { await released.open() }
            await released.open()
            try await holder.value
            return value
        } catch {
            await released.open()
            _ = try? await holder.value
            throw error
        }
    }

    private struct NeverQueued: Error { let expected: Int }

    /// 待ちが `count` 件になるまで順番を譲る。ならなければ固まらずに失敗する。
    private func waitForWaiters(_ count: Int, _ control: RequestLoadControl, lane: String) async throws {
        for _ in 0..<2_000_000 {
            if await control.searches.waitingCount(lane: lane) == count { return }
            await Task.yield()
        }
        throw NeverQueued(expected: count)
    }

    @Test func columnScreenRequestsAllSucceed() async throws {
        let fx = try TestLibraryFixture(name: "SQ-COLUMNS", bookCount: 3); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let control = makeLoadControl(maxWait: .seconds(3600))
        let uris = ["books", "facets/genre", "facets/author", "facets/series"]
            .map { "/api/v1/libraries/\(lib.uuid)/\($0)" }
        try await makeCore([lib], loadControl: control).buildApplication().test(.router) { client in
            let statuses = try await holdingSlot(control, lane: lib.uuid) { release in
                try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                    for uri in uris {
                        group.addTask {
                            try await client.execute(uri: uri, method: .get, headers: Self.readHeaders) { $0.status }
                        }
                    }
                    try await waitForWaiters(uris.count, control, lane: lib.uuid)
                    await release()
                    return try await group.reduce(into: []) { $0.append($1) }
                }
            }
            #expect(statuses == Array(repeating: .ok, count: uris.count))
        }
        #expect(await control.searches.lanes.isEmpty)
    }

    @Test func busyLibraryAnswers503() async throws {
        let busy = try TestLibraryFixture(name: "SQ-BUSY", bookCount: 1); defer { busy.cleanup() }
        let other = try TestLibraryFixture(name: "SQ-OTHER", bookCount: 1); defer { other.cleanup() }
        let (busyLib, otherLib) = (busy.servedLibrary(), other.servedLibrary())
        let control = makeLoadControl(maxWait: .zero)
        try await makeCore([busyLib, otherLib], loadControl: control).buildApplication().test(.router) { client in
            try await holdingSlot(control, lane: busyLib.uuid) { _ in
                for uri in searchURIs(busyLib.uuid) {
                    try await client.execute(uri: uri, method: .get, headers: Self.readHeaders) { response in
                        #expect(response.status == .serviceUnavailable, "\(uri)")
                        #expect(response.headers[.retryAfter] == "2", "\(uri)")
                        let body = try JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
                        #expect(body.error.code == "busy", "\(uri)")
                        #expect(body.error.message == "The server is busy. Wait a moment and try again.", "\(uri)")
                    }
                }
                for uri in searchURIs(otherLib.uuid) {
                    try await client.execute(uri: uri, method: .get, headers: Self.readHeaders) { response in
                        #expect(response.status == .ok, "\(uri)")
                    }
                }
            }
            // Once the slot is free the same requests go through, even with no time to wait.
            for uri in searchURIs(busyLib.uuid) {
                try await client.execute(uri: uri, method: .get, headers: Self.readHeaders) { response in
                    #expect(response.status == .ok, "\(uri)")
                }
            }
        }
    }

    @Test func twoServersShareTheQueue() async throws {
        let fx = try TestLibraryFixture(name: "SQ-SHARED", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let control = makeLoadControl(maxWait: .zero)
        let first = makeCore([lib], loadControl: control)
        let second = makeCore([lib], loadControl: control)
        let separate = makeCore([lib], loadControl: nil)
        let uri = "/api/v1/libraries/\(lib.uuid)/books"

        func status(_ core: LibraryServerCore) async throws -> HTTPResponse.Status {
            try await core.buildApplication().test(.router) { client in
                try await client.execute(uri: uri, method: .get, headers: Self.readHeaders) { $0.status }
            }
        }
        try await first.queued(first.loadControl.searches, lane: lib.uuid, makeContext()) {
            let whileHeld = try await (shared: status(second), separate: status(separate))
            #expect(whileHeld.shared == .serviceUnavailable)
            #expect(whileHeld.separate == .ok)
        }
        #expect(try await status(second) == .ok)
    }

    @Test func invalidArgumentsAreRefusedBeforeQueueing() async throws {
        let fx = try TestLibraryFixture(name: "SQ-INVALID", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let control = makeLoadControl(maxWait: .zero)
        // [{"column":"nope","value":"x"}]
        let unknownColumn = "%5B%7B%22column%22%3A%22nope%22%2C%22value%22%3A%22x%22%7D%5D"
        // (path and query, expected code)
        let cases: [(String, String?)] = [
            ("books?sort=nope", nil),
            ("books?order=nope", nil),
            ("books?browse=\(unknownColumn)", nil),
            ("facets/nope", nil),
            ("facets/genre?browse=\(unknownColumn)", nil),
            ("books?q=%2F%28ab%2F", "invalid_pattern"),
            ("facets/genre?q=%2F%28ab%2F", "invalid_pattern"),
            ("books?q=path%3A%2Fx%2F", "path_not_allowed"),
            ("facets/genre?q=path%3A%2Fx%2F", "path_not_allowed"),
        ]
        try await makeCore([lib], loadControl: control).buildApplication().test(.router) { client in
            try await holdingSlot(control, lane: lib.uuid) { _ in
                for (path, code) in cases {
                    try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/\(path)", method: .get,
                                             headers: Self.readHeaders) { response in
                        #expect(response.status == .badRequest, "\(path)")
                        let body = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
                        #expect(body?.error.code == code, "\(path)")
                    }
                }
            }
        }
    }

    /// 枠が埋まっている間に 3 つの検索を並べ、待つ間に `change` を起こしてから枠を放したときの応答。
    private func responsesAfterWaiting(_ core: LibraryServerCore, _ control: RequestLoadControl, lane: String,
                                       change: @Sendable () throws -> Void) async throws -> [TestResponse] {
        try await core.buildApplication().test(.router) { client in
            try await holdingSlot(control, lane: lane) { release in
                try await withThrowingTaskGroup(of: TestResponse.self) { group in
                    let uris = searchURIs(lane)
                    for uri in uris {
                        group.addTask {
                            try await client.execute(uri: uri, method: .get, headers: Self.readHeaders) { $0 }
                        }
                    }
                    try await waitForWaiters(uris.count, control, lane: lane)
                    try change()
                    await release()
                    return try await group.reduce(into: []) { $0.append($1) }
                }
            }
        }
    }

    @Test func libraryClosedWhileWaitingAnswers503() async throws {
        let fx = try TestLibraryFixture(name: "SQ-CLOSED", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let control = makeLoadControl(maxWait: .seconds(3600))
        let responses = try await responsesAfterWaiting(makeCore([lib], loadControl: control), control, lane: lib.uuid) {
            fx.db.close()
        }
        #expect(responses.map(\.status) == Array(repeating: .serviceUnavailable, count: 3))
        // The library is gone, not busy: no code and no Retry-After.
        #expect(responses.allSatisfy { $0.headers[.retryAfter] == nil && $0.body.readableBytes == 0 })
    }

    @Test func libraryLockedWhileWaitingAnswers403() async throws {
        let fx = try TestLibraryFixture(name: "SQ-LOCKED", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let control = makeLoadControl(maxWait: .seconds(3600))
        let responses = try await responsesAfterWaiting(makeCore([lib], loadControl: control), control, lane: lib.uuid) {
            try fx.db.setLibrarySetting(key: "lock_password_hash", value: "locked-while-waiting")
        }
        #expect(responses.map(\.status) == Array(repeating: .forbidden, count: 3))
        #expect(responses.allSatisfy { $0.headers[.init("X-Library-Locked")!] == "1" })
    }

    @Test func libraryUnservedWhileWaitingAnswers404() async throws {
        struct Source: LibraryServerDataSource {
            let libraries: LockedValue<[ServedLibrary]>
            func servedLibraries() async -> [ServedLibrary] { libraries.value }
        }
        let fx = try TestLibraryFixture(name: "SQ-UNSERVED", bookCount: 1); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let served = LockedValue([lib])
        let control = makeLoadControl(maxWait: .seconds(3600))
        let core = LibraryServerCore(config: .init(port: 0, token: "R"), dataSource: Source(libraries: served),
                                     loadControl: control)
        let responses = try await responsesAfterWaiting(core, control, lane: lib.uuid) { served.set([]) }
        #expect(responses.map(\.status) == Array(repeating: .notFound, count: 3))
    }

    /// 通れない要求は、枠が埋まっていても並ばずに断る（並べば `maxWait` 0 なので 503 になる）。
    @Test func accessIsCheckedBeforeQueueing() async throws {
        let fx = try TestLibraryFixture(name: "SQ-ACCESS", bookCount: 1, locked: true, password: "pw")
        defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let grants = [
            Grant(id: "all", label: "all", token: "ALL", tier: .read, scope: .all, createdAt: .now),
            Grant(id: "other", label: "other", token: "OTHER", tier: .read, scope: .libraries(["other"]), createdAt: .now),
        ]
        let control = makeLoadControl(maxWait: .zero)
        let core = LibraryServerCore(config: .init(port: 0, token: "R", grantsProvider: { grants }),
                                     dataSource: StaticLibraryDataSource(libraries: [lib]), loadControl: control)
        let cases: [(headers: HTTPFields, status: HTTPResponse.Status)] = [
            ([:], .unauthorized),
            ([.authorization: "Bearer ALL"], .forbidden),
            ([.authorization: "Bearer OTHER"], .notFound),
        ]
        try await core.buildApplication().test(.router) { client in
            try await holdingSlot(control, lane: lib.uuid) { _ in
                for uri in searchURIs(lib.uuid) {
                    for (headers, status) in cases {
                        try await client.execute(uri: uri, method: .get, headers: headers) { response in
                            #expect(response.status == status, "\(uri)")
                        }
                    }
                }
            }
        }
    }

    @Test func viewerCredentialsCountAsTheirIssuer() async throws {
        let temp = TemporaryDefaults("search-queue-issuer"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let grant = Grant(id: "ga", label: "a", token: "GA", tier: .read, scope: .all, createdAt: .now)

        func issue(_ bookID: Int, grantID: String? = nil, bucket: String? = nil) -> String {
            store.issue(libraryUUID: "L", bookID: bookID, bookStamp: "s", issuer: .sharedServer,
                        lockCredential: nil, issuedByGrantID: grantID, issuerBucket: bucket).token
        }
        /// 認証の中間処理を通った要求の主体。
        func principal(_ key: String, bookID: Int, grants: [Grant]?) async throws -> String {
            let grantsProvider: (@Sendable () -> [Grant])? = if let grants { { grants } } else { nil }
            let router = Router(context: LibraryRequestContext.self)
            router.add(middleware: BearerAuthMiddleware<LibraryRequestContext>(
                token: "R", editToken: "W", adminTier: false, grantsProvider: grantsProvider,
                sessionTokenStore: SessionTokenStore(), viewerTokens: store))
            router.get("api/v1/libraries/:lib/books/:id/manifest") { _, context in context.loadPrincipal }
            return try await Application(router: router).test(.router) { client in
                try await client.execute(uri: "/api/v1/libraries/L/books/\(bookID)/manifest", method: .get,
                                         headers: [.authorization: "Bearer \(key)"]) { response in
                    try #require(response.status == .ok)
                    return String(buffer: response.body)
                }
            }
        }

        let fromGrant = try await principal("GA", bookID: 1, grants: [grant])
        #expect(fromGrant == "ga")
        #expect(try await principal(issue(1, grantID: "ga"), bookID: 1, grants: [grant]) == fromGrant)
        #expect(try await principal(issue(2, grantID: "ga"), bookID: 2, grants: [grant]) == fromGrant)

        let fromFixed = try await principal("R", bookID: 1, grants: nil)
        let bucket = ViewerTokenStore.fixedTokenBucket("R")
        #expect(try await principal(issue(3, bucket: bucket), bookID: 3, grants: nil) == fromFixed)
        #expect(try await principal(issue(4, bucket: bucket), bookID: 4, grants: nil) == fromFixed)
        #expect(try await principal("W", bookID: 1, grants: nil) != fromFixed)

        #expect(try await principal(issue(5), bookID: 5, grants: nil) == "local-viewer")
        #expect(try await principal(issue(6), bookID: 6, grants: nil) == "local-viewer")
    }

    /// 待ちの締め切りは、渡せばその時刻から、渡さなければ要求が届いた時刻から数える。
    @Test func waitIsCountedFromTheGivenInstant() async throws {
        let control = makeLoadControl(maxWait: .seconds(3600))
        let core = makeCore([], loadControl: control)
        let context = makeContext()
        try await holdingSlot(control, lane: "L") { release in
            let error = await #expect(throws: CodedErrorResponse.self) {
                try await core.queued(control.searches, lane: "L", context,
                                      waitFrom: .now.advanced(by: .seconds(-7200))) {}
            }
            #expect(error?.code == "busy")

            let waiting = Task { try await core.queued(control.searches, lane: "L", context) { "ran" } }
            try await waitForWaiters(1, control, lane: "L")
            await release()
            #expect(try await waiting.value == "ran")
        }
    }

    /// 待つ間に取り消された要求は、混雑の応答に変えない。
    @Test func cancelledWaitIsNotReportedAsBusy() async throws {
        let control = makeLoadControl(maxWait: .seconds(3600))
        let core = makeCore([], loadControl: control)
        let context = makeContext()
        try await holdingSlot(control, lane: "L") { _ in
            let waiting = Task { try await core.queued(control.searches, lane: "L", context) {} }
            try await waitForWaiters(1, control, lane: "L")
            waiting.cancel()
            await #expect(throws: CancellationError.self) { try await waiting.value }
        }
        #expect(await control.searches.lanes.isEmpty)
    }
}
