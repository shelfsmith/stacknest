// SPDX-License-Identifier: MIT
import Testing
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOEmbedded
import LibraryServerAPI
import AppCore
import StackNestTestSupport
@testable import LibraryServer

/// 口の門。127.0.0.1 の口（`allowedAuthorities` のある設定）は Host（authority）・Origin・Sec-Fetch-Site を確かめ、
/// 共有の口（欄が nil）は別のオリジンからの書き込みを断る（共有の口の Host は `SharedHostGateTests`）。どちらも保護のヘッダの次・ほかのどの道よりも前に掛かる。
@Suite("Endpoint gate checks Host, Origin and fetch metadata")
struct EndpointGateTests {

    private static let port = 51234
    private static let localAuthorities: Set<String> = [
        "127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)",
    ]

    // MARK: - authority の表

    @Test(arguments: ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)", "LOCALHOST:\(port)"])
    func allowedAuthorityMatches(_ authority: String) {
        #expect(isAllowedAuthority(authority, allowed: Self.localAuthorities))
    }

    @Test(arguments: ["evil.example", "localhost", "localhost:\(port + 1)", "localhost.:\(port)",
                      "a@localhost:\(port)", "", nil] as [String?])
    func otherAuthorityIsRejected(_ authority: String?) {
        #expect(!isAllowedAuthority(authority, allowed: Self.localAuthorities))
    }

    // MARK: - 同じオリジンの表

    @Test(arguments: [
        ("http://host:8080", "host:8080"),
        ("https://host:8080", "host:8080"),
        ("http://host", "host:80"),
        ("http://host", "host"),
        ("http://host:80", "host"),
        ("HTTP://HOST:8080", "host:8080"),
        ("http://host:8080", "HOST:8080"),
        ("http://[::1]:8080", "[::1]:8080"),
        ("http://[fd7a::1]", "[fd7a::1]:80"),
        ("https://host", "host:443"),
        ("https://host:443", "host:443"),
    ] as [(String, String?)])
    func sameOriginMatches(_ origin: String, _ authority: String?) {
        #expect(isSameOriginWrite(origin: origin, authority: authority))
    }

    @Test(arguments: [
        ("http://other:8080", "host:8080"),
        ("http://host:8081", "host:8080"),
        ("http://host", "host:8080"),
        ("null", "host:8080"),
        ("", "host:8080"),
        ("host:8080", "host:8080"),
        ("http://host:8080/path", "host:8080"),
        ("http://user@host:8080", "host:8080"),
        ("http://host:8080 http://host:8080", "host:8080"),
        ("http://[::1]:8080", "[::2]:8080"),
        ("http://host:8080", nil),
        ("http://host:8080", ""),
        ("https://host", "host"),
        ("https://host", "host:80"),
        ("http://host", "host:443"),
        ("ftp://host:8080", "host:8080"),
        ("ws://host:8080", "host:8080"),
    ] as [(String, String?)])
    func otherOriginIsRejected(_ origin: String, _ authority: String?) {
        #expect(!isSameOriginWrite(origin: origin, authority: authority))
    }

    // MARK: - 中間処理を直接呼ぶ

    /// 試験の枠組み（`.router`）と同じ形のコンテキスト。
    private func context() -> LibraryRequestContext {
        LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(),
                                            logger: Logger(label: "endpoint-gate-test")))
    }

    private func request(_ method: HTTPRequest.Method = .get, authority: String?,
                         path: String = "/api/v1/libraries", headers: HTTPFields = [:]) -> Request {
        Request(head: HTTPRequest(method: method, scheme: "http", authority: authority, path: path,
                                  headerFields: headers),
                body: RequestBody(buffer: ByteBuffer()))
    }

    private func pass(_ gate: EndpointGateMiddleware, _ request: Request) async throws {
        let response = try await gate.handle(request, context: context()) { _, _ in Response(status: .ok) }
        #expect(response.status == .ok)
    }

    private func expectForbidden(_ gate: EndpointGateMiddleware, _ request: Request,
                                 sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(sourceLocation: sourceLocation) {
            try await pass(gate, request)
        } throws: { error in
            (error as? HTTPError)?.status == .forbidden
        }
    }

    private var localGate: EndpointGateMiddleware { EndpointGateMiddleware(allowedAuthorities: Self.localAuthorities) }
    private var sharedGate: EndpointGateMiddleware { EndpointGateMiddleware(allowedAuthorities: nil) }
    private let ok = "127.0.0.1:\(port)"

    @Test func localGateRejectsOtherAuthority() async throws {
        await expectForbidden(localGate, request(authority: "evil.example:\(Self.port)"))
        await expectForbidden(localGate, request(authority: nil))
        try await pass(localGate, request(authority: ok))
    }

    @Test func localGateRejectsAnyOrigin() async throws {
        await expectForbidden(localGate, request(authority: ok, headers: [.origin: "http://\(ok)"]))
        await expectForbidden(localGate, request(.post, authority: ok, headers: [.origin: "null"]))
    }

    @Test func localGateChecksFetchSite() async throws {
        let site = HTTPField.Name("Sec-Fetch-Site")!
        await expectForbidden(localGate, request(authority: ok, headers: [site: "cross-site"]))
        await expectForbidden(localGate, request(authority: ok, headers: [site: "same-site"]))
        try await pass(localGate, request(authority: ok, headers: [site: "same-origin"]))
        try await pass(localGate, request(authority: ok, headers: [site: "none"]))
        try await pass(localGate, request(authority: ok))
    }

    @Test func sharedGateRejectsCrossOriginWrites() async throws {
        let authority = "nas.local:8080"
        await expectForbidden(sharedGate, request(.post, authority: authority,
                                                  headers: [.origin: "http://other.example:8080"]))
        await expectForbidden(sharedGate, request(.patch, authority: authority, headers: [.origin: "null"]))
        await expectForbidden(sharedGate, request(.post, authority: authority, headers: [.origin: "null"]))
        try await pass(sharedGate, request(.post, authority: authority, headers: [.origin: "http://nas.local:8080"]))
        try await pass(sharedGate, request(.delete, authority: authority))
        try await pass(sharedGate, request(.get, authority: authority, headers: [.origin: "http://other.example"]))
        try await pass(sharedGate, request(.head, authority: authority, headers: [.origin: "http://other.example"]))
    }

    /// 回帰: `sharedHostNames` が nil の共有の口は Host を見ない（Host の確かめは `SharedHostGateTests`）。
    @Test func sharedGateIgnoresAuthority() async throws {
        try await pass(sharedGate, request(authority: "anything.example"))
        try await pass(sharedGate, request(.post, authority: nil))
    }

    /// CLI が組むのと同じ形の要求（`http://127.0.0.1:<port>`・鍵のヘッダ・JSON の本文・Origin なし・
    /// Sec-Fetch-Site なし）は 127.0.0.1 の口の門を通る。形は `StackNestCLITests` の要求の形の試験で固定している。
    @Test func cliShapedRequestPassesLocalGate() async throws {
        let headers: HTTPFields = [
            .authorization: "Bearer CLI", .acceptLanguage: "ja", .contentType: "application/json",
            HTTPField.Name("X-Library-Token")!: "LT",
        ]
        try await pass(localGate, request(.post, authority: ok, path: "/api/v1/libraries/x/books", headers: headers))
        try await pass(localGate, request(.get, authority: ok, headers: headers))
    }

    // MARK: - 登録の順序（`.router` は authority を `localhost` に固定する）

    private static let referrerPolicy = HTTPField.Name("Referrer-Policy")!

    private func localApp(_ allowed: Set<String>?) -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(host: "127.0.0.1", port: 0, token: "tk", editToken: "CLI", apiOnly: true, adminTier: true,
                          enableLocalLibraryControl: true, allowedAuthorities: allowed),
            dataSource: StaticLibraryDataSource(libraries: [])
        ).buildApplication()
    }

    private static let gatedPaths = ["/api/v1/server/info", "/docs", "/openapi.yaml", "/", "/redoc.standalone.js",
                                     "/api/v1/libraries", "/local/libraries/open", "/no-such-path"]

    @Test func gateRunsBeforeEveryRoute() async throws {
        try await localApp(["127.0.0.1:1"]).test(.router) { client in
            for uri in Self.gatedPaths {
                try await client.execute(uri: uri, method: .get, headers: [.authorization: "Bearer CLI"]) { r in
                    #expect(r.status == .forbidden, "\(uri)")
                    #expect(r.headers[.xContentTypeOptions] == "nosniff", "\(uri)")
                    #expect(r.headers[Self.referrerPolicy] == "no-referrer", "\(uri)")
                    #expect(r.headers[.contentSecurityPolicy] != nil, "\(uri)")
                }
            }
            // 鍵なしでも 401 より先に 403。
            try await client.execute(uri: "/api/v1/libraries", method: .get) { r in
                #expect(r.status == .forbidden)
            }
            try await client.execute(uri: "/local/libraries/open", method: .post) { r in
                #expect(r.status == .forbidden)
            }
        }
    }

    @Test func matchingAuthorityReachesRoutes() async throws {
        try await localApp(["localhost"]).test(.router) { client in
            for uri in ["/api/v1/server/info", "/docs", "/openapi.yaml", "/"] {
                try await client.execute(uri: uri, method: .get) { r in
                    #expect(r.status == .ok, "\(uri)")
                }
            }
            try await client.execute(uri: "/api/v1/libraries", method: .get,
                                     headers: [.authorization: "Bearer CLI"]) { r in
                #expect(r.status == .ok)
            }
            try await client.execute(uri: "/api/v1/libraries", method: .get) { r in
                #expect(r.status == .unauthorized)
            }
        }
    }

    /// CLI と同じ形の書き込み（JSON の本文と `Content-Type`・Origin なし）がルーターを通って道に届く。
    @Test func cliShapedWriteReachesRoute() async throws {
        try await localApp(["localhost"]).test(.router) { client in
            try await client.execute(
                uri: "/local/libraries/close", method: .post,
                headers: [.authorization: "Bearer CLI", .contentType: "application/json", .acceptLanguage: "ja"],
                body: ByteBuffer(string: #"{"uuid":"00000000-0000-0000-0000-000000000000"}"#)
            ) { r in
                // 閉じる実装を渡していないので 501（門と認証は通った）。
                #expect(r.status == .notImplemented)
            }
            try await client.execute(
                uri: "/local/libraries/close", method: .post,
                headers: [.authorization: "Bearer CLI", .contentType: "application/json",
                          .origin: "http://localhost"],
                body: ByteBuffer(string: #"{"uuid":"00000000-0000-0000-0000-000000000000"}"#)
            ) { r in
                #expect(r.status == .forbidden)
            }
        }
    }

    /// 外部ビューアと同じ形の要求（本の鍵の `Authorization`・POST に `Content-Type`・Origin なし）は、
    /// 本の鍵だけの 127.0.0.1 の口の門を通って道に届く。Origin を付けると門で 403。
    @Test func viewerShapedRequestsReachBookRoutes() async throws {
        let fx = try TestLibraryFixture(name: "EG1", bookCount: 0); defer { fx.cleanup() }
        let (id, _) = try fx.addFolderBook(imageCount: 3)
        let lib = fx.servedLibrary()
        let temp = TemporaryDefaults("endpoint-gate-viewer"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let stamp = ViewerTokenRecord.bookStamp(dateAdded: try #require(try lib.db.fetchBook(id: id)).dateAdded)
        let token = store.issue(libraryUUID: lib.uuid, bookID: id, bookStamp: stamp, issuer: .localEndpoint,
                                lockCredential: nil).token
        let app = LibraryServerCore(
            config: .init(host: "127.0.0.1", port: 0, token: "unused-read", apiOnly: true, adminTier: true,
                          viewerTokens: store, viewerTokenIssuer: .localEndpoint, acceptsPrincipalTokens: false,
                          acceptsQueryCredential: false, allowedAuthorities: ["localhost"]),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        let base = "/api/v1/libraries/\(lib.uuid)/books/\(id)"
        try await app.test(.router) { client in
            try await client.execute(uri: "\(base)/manifest", method: .get,
                                     headers: [.authorization: "Bearer \(token)"]) { r in
                #expect(r.status == .ok)
            }
            try await client.execute(uri: "\(base)/progress", method: .post,
                                     headers: [.authorization: "Bearer \(token)", .contentType: "application/json"],
                                     body: .init(string: #"{"page": 2}"#)) { r in
                #expect(r.status == .ok)
            }
            try await client.execute(uri: "\(base)/progress", method: .post,
                                     headers: [.authorization: "Bearer \(token)", .contentType: "application/json",
                                               .origin: "http://localhost"],
                                     body: .init(string: #"{"page": 1}"#)) { r in
                #expect(r.status == .forbidden)
            }
        }
        #expect(try fx.db.loadViewerState(bookID: id).lastPage == 2)
    }

    /// 回帰: 欄が nil の共有の口は、静的ファイルも Origin 付きの GET も今どおり。
    @Test func sharedEndpointServesStaticFilesAsBefore() async throws {
        let app = LibraryServerCore(config: .init(port: 0, token: "tk"),
                                    dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
        try await app.test(.router) { client in
            for uri in ["/", "/app.js", "/api/v1/server/info"] {
                try await client.execute(uri: uri, method: .get, headers: [.origin: "http://other.example"]) { r in
                    #expect(r.status == .ok, "\(uri)")
                }
            }
        }
    }

    @Test func sharedEndpointRejectsCrossOriginWrite() async throws {
        let grants = [Grant(id: "adm", label: "admin", token: "ADM", tier: .admin, scope: .all,
                            createdAt: Date(timeIntervalSince1970: 0))]
        let app = LibraryServerCore(config: .init(port: 0, token: "u", grantsProvider: { grants }),
                                    dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/session", method: .post,
                                     headers: [.authorization: "Bearer ADM", .origin: "http://other.example"]) { r in
                #expect(r.status == .forbidden)
                #expect(r.headers[.xContentTypeOptions] == "nosniff")
            }
            try await client.execute(uri: "/api/v1/session", method: .post,
                                     headers: [.authorization: "Bearer ADM", .origin: "http://localhost"]) { r in
                #expect(r.status == .ok)
            }
            try await client.execute(uri: "/api/v1/session", method: .post,
                                     headers: [.authorization: "Bearer ADM"]) { r in
                #expect(r.status == .ok)
            }
        }
    }

    // MARK: - 本物の HTTP/1.1 で authority が届く

    @Test func liveRequestCarriesAuthority() async throws {
        try await localApp(["localhost"]).test(.live) { client in
            try await client.execute(uri: "/api/v1/server/info", method: .get) { r in
                #expect(r.status == .ok)
            }
        }
        try await localApp(["127.0.0.1:1"]).test(.live) { client in
            try await client.execute(uri: "/api/v1/server/info", method: .get) { r in
                #expect(r.status == .forbidden)
            }
        }
    }
}
