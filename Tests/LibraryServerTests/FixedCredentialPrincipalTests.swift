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

/// 固定の読み取りの鍵と編集の鍵は、書庫の鍵と解錠の試行を別々の主体として数える。
/// grant の接続は今までどおり grant の id を主体にする。`grantID` は固定の鍵ではどちらも `legacy` のまま。
@Suite("Fixed credentials are separate principals for library tokens")
struct FixedCredentialPrincipalTests {

    // MARK: - 中間処理が刻む主体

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

    private final class SeenContext: @unchecked Sendable { var value: ProbeContext? }

    private func pass(_ mw: BearerAuthMiddleware<ProbeContext>, path: String = "/api/v1/libraries",
                      headers: HTTPFields = [:]) async throws -> ProbeContext {
        let request = Request(
            head: HTTPRequest(method: .get, scheme: "http", authority: "127.0.0.1", path: path,
                              headerFields: headers),
            body: RequestBody(buffer: ByteBuffer()))
        let seen = SeenContext()
        _ = try await mw.handle(request, context: ProbeContext(source: .init(logger: Logger(label: "principal")))) {
            _, ctx in
            seen.value = ctx
            return Response(status: .ok)
        }
        return try #require(seen.value)
    }

    @Test func readAndEditCredentialsHaveDifferentPrincipals() async throws {
        let mw = BearerAuthMiddleware<ProbeContext>(
            token: "READ-KEY", editToken: "EDIT-KEY", adminTier: false,
            grantsProvider: nil, sessionTokenStore: SessionTokenStore(ttl: .seconds(60)))
        let read = try await pass(mw, headers: [.authorization: "Bearer READ-KEY"])
        let edit = try await pass(mw, headers: [.authorization: "Bearer EDIT-KEY"])
        #expect(read.grantID == "legacy")
        #expect(edit.grantID == "legacy")
        #expect(read.libraryPrincipal != edit.libraryPrincipal)
        #expect(!read.libraryPrincipal.contains("READ-KEY"))
        #expect(!edit.libraryPrincipal.contains("EDIT-KEY"))
        #expect(read.libraryPrincipal == SessionTokenStore.bucket(grantToken: "READ-KEY", grantID: "legacy"))
    }

    /// セッションの鍵は、作った固定の鍵と同じ主体になる。
    @Test func sessionFromFixedCredentialSharesItsPrincipal() async throws {
        let store = SessionTokenStore(ttl: .seconds(60))
        let mw = BearerAuthMiddleware<ProbeContext>(
            token: "READ-KEY", editToken: "EDIT-KEY", adminTier: false,
            grantsProvider: nil, sessionTokenStore: store)
        let session = await store.issue(grantToken: "READ-KEY", grantID: "legacy")
        let viaSession = try await pass(mw, path: "/api/v1/events?token=\(session)")
        let viaHeader = try await pass(mw, headers: [.authorization: "Bearer READ-KEY"])
        #expect(viaSession.libraryPrincipal == viaHeader.libraryPrincipal)
    }

    @Test func grantConnectionKeepsGrantIDAsPrincipal() async throws {
        let grant = Grant(id: "g-1", label: "r", token: "GRANT-TOKEN", tier: .read, scope: .all,
                          createdAt: Date(timeIntervalSince1970: 0))
        let mw = BearerAuthMiddleware<ProbeContext>(
            token: "unused", editToken: nil, adminTier: false,
            grantsProvider: { [grant] }, sessionTokenStore: SessionTokenStore(ttl: .seconds(60)))
        let ctx = try await pass(mw, headers: [.authorization: "Bearer GRANT-TOKEN"])
        #expect(ctx.grantID == "g-1")
        #expect(ctx.fixedCredentialPrincipal == nil)
        #expect(ctx.libraryPrincipal == "g-1")
    }

    // MARK: - HTTP

    private func makeCore(_ lib: ServedLibrary) -> LibraryServerCore {
        LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W"),
                          dataSource: StaticLibraryDataSource(libraries: [lib]))
    }

    private func unlock(_ client: some TestClientProtocol, uuid: String, bearer: String,
                        password: String = "pw") async throws -> (HTTPResponse.Status, String?) {
        var result: (HTTPResponse.Status, String?) = (.ok, nil)
        try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
            headers: [.authorization: "Bearer \(bearer)", .contentType: "application/json"],
            body: .init(string: #"{"password":"\#(password)"}"#)
        ) { r in
            let token = r.status == .ok
                ? try JSONDecoder().decode(UnlockReply.self, from: Data(buffer: r.body)).libraryToken : nil
            result = (r.status, token)
        }
        return result
    }

    private func books(_ client: some TestClientProtocol, uuid: String, bearer: String,
                       libraryToken: String) async throws -> (HTTPResponse.Status, String?) {
        var result: (HTTPResponse.Status, String?) = (.ok, nil)
        try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/books", method: .get,
            headers: [.authorization: "Bearer \(bearer)", .init("X-Library-Token")!: libraryToken]
        ) { r in result = (r.status, r.headers[.init("X-Library-Locked")!]) }
        return result
    }

    /// 読み取りの鍵で解錠した書庫の鍵は、編集の鍵の接続では施錠の 403。逆も同じ。同じ鍵なら通る。
    @Test func libraryTokenOfOneFixedCredentialIsLockedForTheOther() async throws {
        let fx = try TestLibraryFixture(name: "FP1", bookCount: 1, locked: true, password: "pw"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        try await makeCore(lib).buildApplication().test(.router) { client in
            let fromRead = try #require(try await unlock(client, uuid: lib.uuid, bearer: "R").1)
            let fromEdit = try #require(try await unlock(client, uuid: lib.uuid, bearer: "W").1)
            let crossedA = try await books(client, uuid: lib.uuid, bearer: "W", libraryToken: fromRead)
            #expect(crossedA.0 == .forbidden)
            #expect(crossedA.1 == "1")
            let crossedB = try await books(client, uuid: lib.uuid, bearer: "R", libraryToken: fromEdit)
            #expect(crossedB.0 == .forbidden)
            #expect(crossedB.1 == "1")
            #expect(try await books(client, uuid: lib.uuid, bearer: "R", libraryToken: fromRead).0 == .ok)
            #expect(try await books(client, uuid: lib.uuid, bearer: "W", libraryToken: fromEdit).0 == .ok)
        }
    }

    /// 編集の鍵の書庫の鍵が上限まで増えても、読み取りの鍵の書庫の鍵は消えない。
    @Test func libraryTokenCapIsCountedPerFixedCredential() async throws {
        let fx = try TestLibraryFixture(name: "FP2", bookCount: 1, locked: true, password: "pw"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let core = makeCore(lib)
        try await core.buildApplication().test(.router) { client in
            let fromRead = try #require(try await unlock(client, uuid: lib.uuid, bearer: "R").1)
            let fromEdit = try #require(try await unlock(client, uuid: lib.uuid, bearer: "W").1)
            // Fill the edit credential's unit past the cap without repeating the slow password check.
            let credential = try #require(try lib.readLockCredential())
            let editPrincipal = SessionTokenStore.bucket(grantToken: "W", grantID: "legacy")
            for _ in 0..<LibraryTokenStore.maxTokensPerPrincipalAndLibrary {
                _ = await core.tokenStore.issueToken(for: lib.uuid, credential: credential, principal: editPrincipal)
            }
            #expect(try await books(client, uuid: lib.uuid, bearer: "R", libraryToken: fromRead).0 == .ok)
            // The edit credential's own oldest token was dropped by its cap.
            #expect(try await books(client, uuid: lib.uuid, bearer: "W", libraryToken: fromEdit).0 == .forbidden)
        }
    }

    /// 片方の固定の鍵が解錠で締め出されても、もう片方は解錠できる。
    @Test func unlockLockoutIsCountedPerFixedCredential() async throws {
        let fx = try TestLibraryFixture(name: "FP3", bookCount: 1, locked: true, password: "pw"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        try await makeCore(lib).buildApplication().test(.router) { client in
            for _ in 0..<5 {
                let wrong = try await unlock(client, uuid: lib.uuid, bearer: "W", password: "nope")
                #expect(wrong.0 == .forbidden)
            }
            let editAgain = try await unlock(client, uuid: lib.uuid, bearer: "W")
            #expect(editAgain.0 == .tooManyRequests)
            let read = try await unlock(client, uuid: lib.uuid, bearer: "R")
            #expect(read.0 == .ok)
        }
    }
}
