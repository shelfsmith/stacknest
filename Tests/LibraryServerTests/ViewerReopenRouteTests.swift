// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOEmbedded
import Synchronization
import AppCore
import LibraryServerAPI
@testable import LibraryServer

/// `POST /api/v1/viewer/reopen`: 券を確かめ、`reopen` の結果を応答に写す。
@Suite("外部ビューアの開き直しの道")
struct ViewerReopenRouteTests {
    private static let uri = "/api/v1/viewer/reopen"
    private static let signer = ViewerReopenTicketSigner(secret: Data(repeating: 7, count: 32))
    private static let claim = ViewerReopenClaim(
        libraryUUID: "6F9619FF-8B86-D011-B42D-00C04FC964FF", bookID: 42,
        bookStamp: "added:1800000000", viewerBundleIdentifier: "com.example.viewer")
    private static let body = #"{"version":1}"#

    /// `reopen` に届いた券の中身。
    private final class Calls: Sendable {
        private let storage = Mutex<[ViewerReopenClaim]>([])
        var claims: [ViewerReopenClaim] { storage.withLock { $0 } }
        func add(_ claim: ViewerReopenClaim) { storage.withLock { $0.append(claim) } }
    }

    private func endpoint(_ calls: Calls, signer: ViewerReopenTicketSigner? = Self.signer,
                          result: ViewerReopenResult = .handedOver) -> ViewerReopenEndpoint {
        ViewerReopenEndpoint(signer: { signer }, reopen: { calls.add($0); return result })
    }

    /// 127.0.0.1 の口と同じ形（`.router` の試験の authority は `localhost`）。
    private func localCore(_ endpoint: ViewerReopenEndpoint?, libraries: [ServedLibrary] = [],
                           viewerTokens: ViewerTokenStore? = nil, grants: [Grant]? = nil,
                           acceptsPrincipalTokens: Bool = true,
                           allowedAuthorities: Set<String> = ["localhost"]) -> LibraryServerCore {
        var provider: (@Sendable () -> [Grant])?
        if let grants { provider = { grants } }
        return LibraryServerCore(
            config: .init(host: "127.0.0.1", port: 0, token: "unused-read", editToken: "cli-token",
                          apiOnly: true, adminTier: true, grantsProvider: provider,
                          viewerTokens: viewerTokens, viewerTokenIssuer: .localEndpoint,
                          acceptsPrincipalTokens: acceptsPrincipalTokens,
                          acceptsQueryCredential: false, allowedAuthorities: allowedAuthorities,
                          viewerReopen: endpoint),
            dataSource: StaticLibraryDataSource(libraries: libraries))
    }

    private func ticket(_ claim: ViewerReopenClaim = Self.claim) throws -> String {
        try #require(Self.signer.ticket(for: claim))
    }

    private struct Reply {
        let status: HTTPResponse.Status
        let headers: HTTPFields
        let body: String
    }

    private func post(_ client: some TestClientProtocol, uri: String = Self.uri, headers: HTTPFields,
                      body: String = Self.body) async throws -> Reply {
        try await client.execute(uri: uri, method: .post, headers: headers, body: ByteBuffer(string: body)) {
            Reply(status: $0.status, headers: $0.headers, body: String(buffer: $0.body))
        }
    }

    private func bearer(_ value: String) -> HTTPFields { [.authorization: "Bearer \(value)"] }

    // MARK: - 結果と応答

    @Test(arguments: [
        (.handedOver, 200, #"{"result":"handedOver"}"#, nil),
        (.preparing, 202, #"{"result":"preparing"}"#, nil),
        (.disabled, 403, #"{"reason":"disabled"}"#, nil),
        (.starting, 503, #"{"reason":"starting"}"#, "1"),
        (.tooManyRequests(retryAfter: 17), 429, #"{"reason":"tooManyRequests"}"#, "17"),
        (.tooManyRequests(retryAfter: 0), 429, #"{"reason":"tooManyRequests"}"#, "1"),
        (.tooManyRequests(retryAfter: -5), 429, #"{"reason":"tooManyRequests"}"#, "1"),
        (.libraryNotOpen, 409, #"{"reason":"libraryNotOpen"}"#, nil),
        (.ticketInvalidated, 401, #"{"reason":"invalidTicket"}"#, nil),
        (.libraryLocked, 409, #"{"reason":"libraryLocked"}"#, nil),
        (.viewerChanged, 409, #"{"reason":"viewerChanged"}"#, nil),
        (.bookNotFound, 404, #"{"reason":"bookNotFound"}"#, nil),
        (.handoffFailed, 500, #"{"reason":"handoffFailed"}"#, nil),
    ] as [(ViewerReopenResult, Int, String, String?)])
    func mapsEveryResult(_ result: ViewerReopenResult, _ status: Int, _ body: String,
                         _ retryAfter: String?) async throws {
        let calls = Calls()
        let ticket = try ticket()
        try await localCore(endpoint(calls, result: result)).buildApplication().test(.router) { client in
            let r = try await post(client, headers: bearer(ticket))
            #expect(r.status.code == status)
            #expect(r.body == body)
            #expect(r.headers[.retryAfter] == retryAfter)
            #expect(r.headers[.contentType] == "application/json; charset=utf-8")
            #expect(r.headers[.xContentTypeOptions] == "nosniff")
            #expect(r.headers[.init("X-StackNest-Refusal")!] == nil)
        }
        #expect(calls.claims.count == 1)
        #expect(calls.claims.first == Self.claim)
    }

    // MARK: - 券

    private func expectInvalidTicket(_ r: Reply, _ name: String,
                                     sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(r.status == .unauthorized, "\(name)", sourceLocation: sourceLocation)
        #expect(r.body == #"{"reason":"invalidTicket"}"#, "\(name)", sourceLocation: sourceLocation)
    }

    @Test func refusesEverythingButATicket() async throws {
        let calls = Calls()
        let ticket = try ticket()
        let temp = TemporaryDefaults("viewer-reopen-keys"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let bookKey = store.issue(libraryUUID: Self.claim.libraryUUID, bookID: Self.claim.bookID,
                                  bookStamp: Self.claim.bookStamp, issuer: .localEndpoint, lockCredential: nil).token
        let otherSecret = try #require(ViewerReopenTicketSigner(secret: Data(repeating: 8, count: 32))
            .ticket(for: Self.claim))
        var twice = bearer(ticket)
        twice.append(HTTPField(name: .authorization, value: "Bearer \(ticket)"))
        let refused: [(String, String, HTTPFields)] = [
            ("鍵なし", Self.uri, [:]),
            ("空の Bearer", Self.uri, [.authorization: "Bearer "]),
            ("Bearer だけ", Self.uri, [.authorization: "Bearer"]),
            ("Bearer でない", Self.uri, [.authorization: ticket]),
            ("小文字の bearer", Self.uri, [.authorization: "bearer \(ticket)"]),
            ("Bearer の後の空白が 2 つ", Self.uri, [.authorization: "Bearer  \(ticket)"]),
            ("本専用の鍵", Self.uri, bearer(bookKey)),
            ("CLI の鍵", Self.uri, bearer("cli-token")),
            ("別の秘密の券", Self.uri, bearer(otherSecret)),
            ("クエリの券", "\(Self.uri)?token=\(ticket)", [:]),
            ("Authorization が 2 つ", Self.uri, twice),
        ]
        try await localCore(endpoint(calls), viewerTokens: store).buildApplication().test(.router) { client in
            for (name, uri, headers) in refused {
                expectInvalidTicket(try await post(client, uri: uri, headers: headers), name)
            }
            let session = try await post(client, uri: "/api/v1/session", headers: bearer("cli-token"), body: "")
            #expect(session.status == .ok)
            let sessionKey = try JSONDecoder().decode(SessionReply.self, from: Data(session.body.utf8)).sessionToken
            expectInvalidTicket(try await post(client, headers: bearer(sessionKey)), "セッションの鍵")
        }
        let grant = Grant(id: "adm", label: "a", token: "grant-token", tier: .admin, scope: .all,
                          createdAt: Date(timeIntervalSince1970: 0))
        try await localCore(endpoint(calls), grants: [grant]).buildApplication().test(.router) { client in
            expectInvalidTicket(try await post(client, headers: bearer("grant-token")), "グラントの鍵")
        }
        #expect(calls.claims.isEmpty)
    }

    /// 本専用の鍵だけを受ける口でも、券で道が通る。
    @Test func ticketWorksWithoutPrincipalTokens() async throws {
        let calls = Calls()
        let ticket = try ticket()
        try await localCore(endpoint(calls), acceptsPrincipalTokens: false).buildApplication().test(.router) { client in
            let r = try await post(client, headers: bearer(ticket))
            #expect(r.status == .ok)
            expectInvalidTicket(try await post(client, headers: bearer("cli-token")), "CLI の鍵")
        }
        #expect(calls.claims.count == 1)
    }

    /// 秘密は要求のたびに読む。無ければどの券も通らない。
    @Test func theSignerIsReadForEveryRequest() async throws {
        let calls = Calls()
        let ticket = try ticket()
        let current = CurrentSigner()
        let endpoint = ViewerReopenEndpoint(signer: { current.value }, reopen: { calls.add($0); return .handedOver })
        try await localCore(endpoint).buildApplication().test(.router) { client in
            expectInvalidTicket(try await post(client, headers: bearer(ticket)), "秘密なし")
            current.value = Self.signer
            let r = try await post(client, headers: bearer(ticket))
            #expect(r.status == .ok)
            current.value = ViewerReopenTicketSigner(secret: Data(repeating: 9, count: 32))
            expectInvalidTicket(try await post(client, headers: bearer(ticket)), "作り直した秘密")
        }
        #expect(calls.claims.count == 1)
    }

    /// 本文を受け取る間に券が無効にされたら、頼みを通さない。
    @Test func ticketInvalidatedWhileReadingTheBodyIsRefused() async throws {
        let calls = Calls()
        let ticket = try ticket()
        let reads = Mutex(0)
        let endpoint = ViewerReopenEndpoint(
            signer: {
                let first = reads.withLock { $0 += 1; return $0 == 1 }
                return first ? Self.signer : ViewerReopenTicketSigner(secret: Data(repeating: 9, count: 32))
            },
            reopen: { calls.add($0); return .handedOver })
        try await localCore(endpoint).buildApplication().test(.router) { client in
            expectInvalidTicket(try await post(client, headers: bearer(ticket)), "本文の後に無効")
        }
        #expect(calls.claims.isEmpty)
    }

    /// 途中で差し替えられる秘密。
    private final class CurrentSigner: Sendable {
        private let storage = Mutex<ViewerReopenTicketSigner?>(nil)
        var value: ViewerReopenTicketSigner? {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }
    }

    @Test func ticketOpensNothingElse() async throws {
        let fx = try TestLibraryFixture(name: "Reopen", bookCount: 0); defer { fx.cleanup() }
        let (id, _) = try fx.addFolderBook(imageCount: 3)
        let lib = fx.servedLibrary()
        let temp = TemporaryDefaults("viewer-reopen-routes"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let stamp = ViewerTokenRecord.bookStamp(dateAdded: try #require(try lib.db.fetchBook(id: id)).dateAdded)
        let ticket = try ticket(ViewerReopenClaim(libraryUUID: lib.uuid, bookID: id, bookStamp: stamp,
                                                  viewerBundleIdentifier: "com.example.viewer"))
        let bookKey = store.issue(libraryUUID: lib.uuid, bookID: id, bookStamp: stamp, issuer: .localEndpoint,
                                  lockCredential: nil).token
        let base = "/api/v1/libraries/\(lib.uuid)/books/\(id)"
        let before = try fx.db.loadViewerState(bookID: id).lastPage
        let calls = Calls()
        try await localCore(endpoint(calls), libraries: [lib], viewerTokens: store).buildApplication()
            .test(.router) { client in
                // The book itself is readable with its own key, so a 401 below is about the ticket.
                try await client.execute(uri: "\(base)/manifest", method: .get, headers: bearer(bookKey)) {
                    #expect($0.status == .ok)
                }
                for uri in ["/api/v1/me", "\(base)/manifest", "\(base)/pages/0"] {
                    try await client.execute(uri: uri, method: .get, headers: bearer(ticket)) {
                        #expect($0.status == .unauthorized, "\(uri)")
                    }
                }
                var headers = bearer(ticket)
                headers[.contentType] = "application/json"
                let r = try await post(client, uri: "\(base)/progress", headers: headers, body: #"{"page": 2}"#)
                #expect(r.status == .unauthorized)
            }
        #expect(try fx.db.loadViewerState(bookID: id).lastPage == before)
        #expect(calls.claims.isEmpty)
    }

    // MARK: - 口の門

    @Test func browserRequestsAreRefused() async throws {
        let calls = Calls()
        let ticket = try ticket()
        try await localCore(endpoint(calls)).buildApplication().test(.router) { client in
            var headers = bearer(ticket)
            headers[.origin] = "http://localhost"
            let r = try await post(client, headers: headers)
            #expect(r.status == .forbidden)
            #expect(r.body.isEmpty)
        }
        try await localCore(endpoint(calls), allowedAuthorities: ["127.0.0.1:1"]).buildApplication()
            .test(.router) { client in
                let r = try await post(client, headers: bearer(ticket))
                #expect(r.status == .forbidden)
                #expect(r.body.isEmpty)
            }
        #expect(calls.claims.isEmpty)
    }

    // MARK: - 道の有無

    @Test func routeIsAbsentByDefault() async throws {
        let ticket = try ticket()
        try await localCore(nil).buildApplication().test(.router) { client in
            for headers in [bearer(ticket), bearer("cli-token"), [:]] {
                let r = try await post(client, headers: headers)
                #expect(r.status == .notFound)
            }
        }
    }

    /// 共有サーバの構成では、設定を渡しても道は無い。
    @Test func sharedServerHasNoRoute() async throws {
        let calls = Calls()
        let ticket = try ticket()
        for reopen in [nil, endpoint(calls)] {
            let core = LibraryServerCore(config: .init(port: 0, token: "tk", viewerReopen: reopen),
                                         dataSource: StaticLibraryDataSource(libraries: []))
            try await core.buildApplication().test(.router) { client in
                let r = try await post(client, headers: bearer(ticket))
                #expect(r.status == .notFound)
            }
        }
        #expect(calls.claims.isEmpty)
    }

    /// 発行先と `allowedAuthorities` の両方がそろわない口では、設定を渡しても道は無い。
    @Test(arguments: [(.localEndpoint, nil), (.sharedServer, ["localhost"])] as [(ViewerTokenIssuer, Set<String>?)])
    func routeNeedsTheLocalEndpointAndItsGate(_ issuer: ViewerTokenIssuer, _ authorities: Set<String>?) async throws {
        let calls = Calls()
        let ticket = try ticket()
        let core = LibraryServerCore(
            config: .init(port: 0, token: "tk", viewerTokenIssuer: issuer, allowedAuthorities: authorities,
                          viewerReopen: endpoint(calls)),
            dataSource: StaticLibraryDataSource(libraries: []))
        try await core.buildApplication().test(.router) { client in
            let r = try await post(client, headers: bearer(ticket))
            #expect(r.status == .notFound)
        }
        #expect(calls.claims.isEmpty)
    }

    // MARK: - 本文

    /// 全体がちょうど `length` バイトの、正しい本文。
    private static func body(length: Int) -> String {
        let empty = #"{"version":1,"pad":""}"#
        return #"{"version":1,"pad":""# + String(repeating: "a", count: length - empty.utf8.count) + #""}"#
    }

    @Test func bodyRules() async throws {
        let calls = Calls()
        let ticket = try ticket()
        let refused: [(String, Int)] = [
            ("", 400), ("not json", 400), ("[]", 400), ("{}", 400), (#"{"version":2}"#, 400),
            (#"{"version":"1"}"#, 400), (Self.body(length: 1025), 413), (String(repeating: "x", count: 4096), 413),
        ]
        let accepted = [Self.body, #"{"version":1,"path":"/x","page":3}"#, Self.body(length: 1024)]
        try await localCore(endpoint(calls)).buildApplication().test(.router) { client in
            for (body, status) in refused {
                let r = try await post(client, headers: bearer(ticket), body: body)
                #expect(r.status.code == status, "\(body.prefix(40))")
                #expect(r.body.isEmpty, "\(body.prefix(40))")
                expectInvalidTicket(try await post(client, headers: bearer("x.y"), body: body), "\(body.prefix(40))")
            }
            #expect(calls.claims.isEmpty)
            for body in accepted {
                // No Content-Type here.
                let r = try await post(client, headers: bearer(ticket), body: body)
                #expect(r.status == .ok, "\(body.prefix(40))")
            }
            var headers = bearer(ticket)
            headers[.contentType] = "text/plain"
            let r = try await post(client, headers: headers)
            #expect(r.status == .ok)
        }
        #expect(calls.claims.count == accepted.count + 1)
    }

    // MARK: - ログ

    private struct CapturingLogHandler: LogHandler {
        final class Lines: Sendable {
            private let storage = Mutex<[String]>([])
            var all: [String] { storage.withLock { $0 } }
            func add(_ line: String) { storage.withLock { $0.append(line) } }
        }
        let lines: Lines
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .trace
        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }
        func log(level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?, source: String,
                 file: String, function: String, line: UInt) {
            lines.add("\(message) \(self.metadata) \(metadata ?? [:])")
        }
    }

    /// 要求のロガーをいちばん細かくしても、券と券の中身は出ない。
    @Test func requestLogsDoNotContainTheTicket() async throws {
        let ticket = try ticket()
        let lines = CapturingLogHandler.Lines()
        let logger = Logger(label: "viewer-reopen-test") { _ in CapturingLogHandler(lines: lines) }
        logger.trace("probe")
        #expect(lines.all.count == 1)
        for (result, status) in [(ViewerReopenResult.handedOver, 200), (.handoffFailed, 500)] {
            let calls = Calls()
            let responder = localCore(endpoint(calls, result: result)).buildRouter().buildResponder()
            for (body, expected) in [(Self.body, status), ("not json", 400), (String(repeating: "x", count: 2000), 413)] {
                let request = Request(
                    head: HTTPRequest(method: .post, scheme: "http", authority: "localhost", path: Self.uri,
                                      headerFields: bearer(ticket)),
                    body: RequestBody(buffer: ByteBuffer(string: body)))
                let context = LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(), logger: logger))
                // Refusals without a body are thrown; the application turns them into responses.
                let code: Int
                do {
                    code = try await responder.respond(to: request, context: context).status.code
                } catch let error as HTTPError {
                    code = error.status.code
                }
                #expect(code == expected)
            }
            #expect(calls.claims.count == 1)
        }
        for line in lines.all {
            #expect(!line.contains(ticket))
            #expect(!line.contains(Self.claim.libraryUUID))
            #expect(!line.contains(Self.claim.viewerBundleIdentifier))
        }
    }
}
