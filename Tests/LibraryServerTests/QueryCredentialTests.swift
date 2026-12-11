// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// `?token=` のクエリで受ける鍵は、`GET /api/v1/events` のセッションの鍵だけ。
/// ほかの道・ほかのメソッド・永続の鍵・クエリを受けない口では、クエリの鍵は無いものとして扱う（401）。
/// 書庫の鍵は `X-Library-Token` のヘッダだけで受ける。
@Suite("Query credentials are limited to the event stream")
struct QueryCredentialTests {

    // MARK: - 受け口の表（中間処理を直接呼ぶ）

    /// 中間処理を直接呼ぶための最小のコンテキスト（ロガーだけを持つ）。
    struct ProbeContext: RequestContext, RoleHoldingContext {
        struct Source: RequestContextSource { let logger: Logger }
        var coreContext: CoreRequestContextStorage
        var role: TokenRole = .read
        var tier: AccessTier = .read
        var scope: GrantScope = .all
        var grantID: String = "legacy"
        var fixedCredentialPrincipal: String? = nil
        var viewerBook: ViewerBookAccess? = nil
        init(source: Source) { coreContext = .init(source: source) }
    }

    private static let grant = Grant(id: "g-1", label: "reader", token: "GRANT-TOKEN", tier: .read,
                                     scope: .all, createdAt: Date(timeIntervalSince1970: 0))

    private func middleware(_ store: SessionTokenStore,
                            acceptsQueryCredential: Bool = true) -> BearerAuthMiddleware<ProbeContext> {
        BearerAuthMiddleware<ProbeContext>(
            token: "unused-read", editToken: nil, adminTier: false,
            grantsProvider: { [Self.grant] }, sessionTokenStore: store,
            acceptsQueryCredential: acceptsQueryCredential)
    }

    /// 中間処理に 1 回通し、通ったら次の段に渡ったコンテキストを返す（通らなければ投げる）。
    private func pass(_ mw: BearerAuthMiddleware<ProbeContext>, method: HTTPRequest.Method,
                      path: String, headers: HTTPFields = [:]) async throws -> ProbeContext {
        let request = Request(
            head: HTTPRequest(method: method, scheme: "http", authority: "127.0.0.1", path: path,
                              headerFields: headers),
            body: RequestBody(buffer: ByteBuffer()))
        let context = ProbeContext(source: .init(logger: Logger(label: "query-credential-test")))
        let seen = SeenContext()
        _ = try await mw.handle(request, context: context) { _, ctx in
            seen.value = ctx
            return Response(status: .ok)
        }
        return try #require(seen.value)
    }

    private final class SeenContext: @unchecked Sendable { var value: ProbeContext? }

    @Test func eventStreamAcceptsSessionTokenInQuery() async throws {
        let store = SessionTokenStore(ttl: .seconds(60))
        let session = await store.issue(grantToken: Self.grant.token, grantID: Self.grant.id)
        let ctx = try await pass(middleware(store), method: .get, path: "/api/v1/events?token=\(session)")
        #expect(ctx.grantID == "g-1")
        #expect(ctx.tier == .read)
    }

    @Test func eventStreamRejectsGrantTokenInQuery() async throws {
        let store = SessionTokenStore(ttl: .seconds(60))
        await expectUnauthorized(middleware(store), .get, "/api/v1/events?token=\(Self.grant.token)")
    }

    @Test func sessionTokenInQueryIsRejectedOffTheEventStream() async throws {
        let store = SessionTokenStore(ttl: .seconds(60))
        let session = await store.issue(grantToken: Self.grant.token, grantID: Self.grant.id)
        let mw = middleware(store)
        await expectUnauthorized(mw, .head, "/api/v1/events?token=\(session)")
        await expectUnauthorized(mw, .get, "/api/v1/events/?token=\(session)")
        await expectUnauthorized(mw, .get, "/api/v1/Events?token=\(session)")
        await expectUnauthorized(mw, .get, "/api/v1/libraries?token=\(session)")
        await expectUnauthorized(mw, .post, "/api/v1/events?token=\(session)")
    }

    @Test func endpointWithoutQueryCredentialsRejectsEventStreamQuery() async throws {
        let store = SessionTokenStore(ttl: .seconds(60))
        let session = await store.issue(grantToken: Self.grant.token, grantID: Self.grant.id)
        await expectUnauthorized(middleware(store, acceptsQueryCredential: false),
                                 .get, "/api/v1/events?token=\(session)")
    }

    /// 回帰: ヘッダとクエリの両方があれば、ヘッダだけで決まる。
    @Test func headerDecidesWhenBothArePresent() async throws {
        let store = SessionTokenStore(ttl: .seconds(60))
        let session = await store.issue(grantToken: Self.grant.token, grantID: Self.grant.id)
        let mw = middleware(store)
        let ctx = try await pass(mw, method: .get, path: "/api/v1/libraries?token=wrong",
                                 headers: [.authorization: "Bearer \(Self.grant.token)"])
        #expect(ctx.grantID == "g-1")
        await expectUnauthorized(mw, .get, "/api/v1/events?token=\(session)",
                                 headers: [.authorization: "Bearer wrong"])
    }

    /// 上限を超えて出されて無効になったセッションの鍵は、イベントの購読でも 401。新しい鍵は通る。
    @Test func sessionTokenDroppedByTheCapIsRejectedOnTheEventStream() async throws {
        let store = SessionTokenStore(ttl: .seconds(600))
        var issued: [String] = []
        for _ in 0...SessionTokenStore.maxTokensPerGrant {
            issued.append(await store.issue(grantToken: Self.grant.token, grantID: Self.grant.id))
        }
        let mw = middleware(store)
        await expectUnauthorized(mw, .get, "/api/v1/events?token=\(issued[0])")
        let ctx = try await pass(mw, method: .get, path: "/api/v1/events?token=\(try #require(issued.last))")
        #expect(ctx.grantID == "g-1")
    }

    private func expectUnauthorized(_ mw: BearerAuthMiddleware<ProbeContext>, _ method: HTTPRequest.Method,
                                    _ path: String, headers: HTTPFields = [:],
                                    sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            _ = try await pass(mw, method: method, path: path, headers: headers)
            Issue.record("\(method) \(path) should be 401", sourceLocation: sourceLocation)
        } catch let error as HTTPError {
            #expect(error.status == .unauthorized, "\(method) \(path)", sourceLocation: sourceLocation)
        } catch {
            Issue.record("\(method) \(path): unexpected \(error)", sourceLocation: sourceLocation)
        }
    }

    // MARK: - ルーターを通した道

    private static let admin = Grant(id: "adm", label: "admin", token: "ADM", tier: .admin, scope: .all,
                                     createdAt: Date(timeIntervalSince1970: 0))

    private func issueSession(_ client: some TestClientProtocol, bearer: String,
                              prefix: String = "/api/v1") async throws -> String {
        try await client.execute(uri: "\(prefix)/session", method: .post,
                                 headers: [.authorization: "Bearer \(bearer)"]) { r in
            #expect(r.status == .ok)
            return try JSONDecoder().decode(SessionReply.self, from: r.body).sessionToken
        }
    }

    @Test func sessionTokenInQueryIsRejectedOnOtherRoutes() async throws {
        let fx = try TestLibraryFixture(name: "QC1", bookCount: 0); defer { fx.cleanup() }
        let (bookID, _) = try fx.addFolderBook(imageCount: 2)
        let lib = fx.servedLibrary()
        let temp = TemporaryDefaults("query-credential"); defer { temp.remove() }
        let app = LibraryServerCore(
            config: .init(port: 0, token: "u", grantRepository: InMemoryGrantRepository(initial: [Self.admin]),
                          viewerTokens: ViewerTokenStore(defaults: temp.defaults)),
            dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
        let book = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)"
        try await app.test(.router) { client in
            let session = try await issueSession(client, bearer: "ADM")
            let cases: [(HTTPRequest.Method, String)] = [
                (.get, "/api/v1/grants"),
                (.get, "\(book)/pages/1"),
                (.post, "\(book)/viewer-token"),
            ]
            for (method, uri) in cases {
                // 同じ要求をヘッダの鍵で出せば通る（道そのものは在る）。
                try await client.execute(uri: uri, method: method,
                                         headers: [.authorization: "Bearer ADM"]) { r in
                    #expect(r.status == .ok, "\(method) \(uri) with header")
                }
                try await client.execute(uri: "\(uri)?token=\(session)", method: method) { r in
                    #expect(r.status == .unauthorized, "\(method) \(uri)?token=<session>")
                }
                try await client.execute(uri: "\(uri)?token=ADM", method: method) { r in
                    #expect(r.status == .unauthorized, "\(method) \(uri)?token=<grant>")
                }
            }
        }
    }

    /// 口の設定がサーバの中間処理に届く: `acceptsQueryCredential: false` で組んだサーバでは、
    /// `/events` でもセッションの鍵のクエリを受けない（401。ルーターの段で終わるので流れは開かない）。
    /// 設定が届かずに流れが開くと応答が終わらないので、時間の上限で失敗にする。
    @Test(.timeLimit(.minutes(1)))
    func serverWithoutQueryCredentialsRejectsEventStreamQuery() async throws {
        let app = LibraryServerCore(
            config: .init(port: 0, token: "u", grantRepository: InMemoryGrantRepository(initial: [Self.admin]),
                          acceptsQueryCredential: false),
            dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
        try await app.test(.router) { client in
            let session = try await issueSession(client, bearer: "ADM")
            try await client.execute(uri: "/api/v1/events?token=\(session)", method: .get) { r in
                #expect(r.status == .unauthorized)
            }
        }
    }

    /// `/local` の道はクエリの鍵を受けない（パスが `/api/v1/events` になりえないので、口の設定によらない）。
    @Test func localEndpointRejectsQueryCredentials() async throws {
        let closes = CloseCounter()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: true,
                          enableLocalLibraryControl: true,
                          closeLibrary: { _ in await closes.bump() }),
            dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
        try await app.test(.router) { client in
            let session = try await issueSession(client, bearer: "W")
            let body = try JSONEncoder().encode(CloseLibraryRequest(uuid: "LIB"))
            try await client.execute(uri: "/local/libraries/close", method: .post,
                                     headers: [.authorization: "Bearer W", .contentType: "application/json"],
                                     body: .init(bytes: Array(body))) { r in
                #expect(r.status == .noContent)
            }
            for token in [session, "W"] {
                try await client.execute(uri: "/local/libraries/close?token=\(token)", method: .post,
                                         headers: [.contentType: "application/json"],
                                         body: .init(bytes: Array(body))) { r in
                    #expect(r.status == .unauthorized)
                }
            }
        }
        #expect(await closes.count == 1)
    }

    private actor CloseCounter {
        var count = 0
        func bump() { count += 1 }
    }

    @Test func libraryTokenIsReadFromHeaderOnly() async throws {
        let fx = try TestLibraryFixture(name: "QC2", bookCount: 0, locked: true, password: "pw123")
        defer { fx.cleanup() }
        let (bookID, _) = try fx.addFolderBook(imageCount: 2)
        let lib = fx.servedLibrary()
        let app = LibraryServerCore(config: .init(port: 0, token: "tk"),
                                    dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
        let page = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/1"
        try await app.test(.router) { client in
            let libraryToken = try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                body: .init(string: #"{"password":"pw123"}"#)
            ) { r in
                struct R: Decodable { let libraryToken: String }
                return try JSONDecoder().decode(R.self, from: Data(buffer: r.body)).libraryToken
            }
            try await client.execute(uri: page, method: .get,
                                     headers: [.authorization: "Bearer tk",
                                               HTTPField.Name("X-Library-Token")!: libraryToken]) { r in
                #expect(r.status == .ok)
            }
            try await client.execute(uri: "\(page)?lt=\(libraryToken)", method: .get,
                                     headers: [.authorization: "Bearer tk"]) { r in
                #expect(r.status == .forbidden)
                #expect(r.headers[HTTPField.Name("X-Library-Locked")!] == "1")
            }
        }
    }
}
