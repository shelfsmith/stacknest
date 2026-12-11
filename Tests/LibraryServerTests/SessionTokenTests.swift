// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// G23 (#9/#10): イベントの購読のクエリに載せる鍵は、短命なセッショントークン。
///
/// `EventSource` はカスタムヘッダを送れないため、購読の鍵だけは URL に置く。そこには永続の grant token ではなく、
/// ヘッダで認証して交換したセッショントークンを載せる。ほかの道はクエリの鍵を受けない。
@Suite("SessionToken")
struct SessionTokenTests {

    private func admin() -> Grant {
        Grant(id: "adm", label: "admin", token: "ADM", tier: .admin, scope: .all,
              createdAt: Date(timeIntervalSince1970: 0))
    }

    private func makeApp(_ grants: [Grant], _ lib: ServedLibrary) -> some ApplicationProtocol {
        LibraryServerCore(config: .init(port: 0, token: "u", editToken: nil, grantsProvider: { grants }),
                          dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
    }

    // MARK: - ストア単体

    @Test func issuedTokenResolvesToGrantToken() async {
        let store = SessionTokenStore(ttl: .seconds(60))
        let s = await store.issue(grantToken: "GRANT", grantID: "g")
        #expect(await store.resolve(s) == "GRANT")
    }

    @Test func unknownTokenResolvesToNil() async {
        let store = SessionTokenStore(ttl: .seconds(60))
        #expect(await store.resolve("nope") == nil)
    }

    @Test func expiredTokenIsRejected() async throws {
        let now = ManualNow()
        let store = SessionTokenStore(ttl: .milliseconds(50), now: { now() })
        let s = await store.issue(grantToken: "GRANT", grantID: "g")
        #expect(await store.resolve(s) == "GRANT")
        now.advance(by: .milliseconds(49))
        #expect(await store.resolve(s) == "GRANT")
        now.advance(by: .milliseconds(2))
        #expect(await store.resolve(s) == nil)
    }

    /// 時計を差し込めるようにした後も、既定（引数なし）の時計は実時間で進み、セッショントークンは失効する。
    @Test func defaultClockStillExpires() async throws {
        let store = SessionTokenStore(ttl: .milliseconds(1))
        let s = await store.issue(grantToken: "GRANT", grantID: "g")
        try await waitUntil("session token expires on the default clock") {
            await store.resolve(s) == nil
        }
    }

    @Test func eachIssueReturnsDistinctToken() async {
        let store = SessionTokenStore(ttl: .seconds(60))
        let a = await store.issue(grantToken: "G", grantID: "g")
        let b = await store.issue(grantToken: "G", grantID: "g")
        #expect(a != b)
    }

    // MARK: - エンドポイントと認証

    @Test func postSessionReturnsTokenForHeaderAuth() async throws {
        let f = try TestLibraryFixture(name: "ST1", bookCount: 1); defer { f.cleanup() }
        try await makeApp([admin()], f.servedLibrary()).test(.router) { client in
            try await client.execute(uri: "/api/v1/session", method: .post,
                                     headers: [.authorization: "Bearer ADM"]) { r in
                #expect(r.status == .ok)
                let dto = try JSONDecoder().decode(SessionReply.self, from: r.body)
                #expect(!dto.sessionToken.isEmpty)
                #expect(dto.sessionToken != "ADM")   // 永続トークンをそのまま返さない
                #expect(dto.expiresIn > 0)
            }
        }
    }

    /// 発行されたセッショントークンでも、`/events` 以外の道の `?token=` クエリは 401。
    @Test func sessionTokenInQueryIsRejectedOffTheEventStream() async throws {
        let f = try TestLibraryFixture(name: "ST2", bookCount: 1); defer { f.cleanup() }
        try await makeApp([admin()], f.servedLibrary()).test(.router) { client in
            var session = ""
            try await client.execute(uri: "/api/v1/session", method: .post,
                                     headers: [.authorization: "Bearer ADM"]) { r in
                session = try JSONDecoder().decode(SessionReply.self, from: r.body).sessionToken
            }
            try await client.execute(uri: "/api/v1/libraries?token=\(session)", method: .get) { r in
                #expect(r.status == .unauthorized)
            }
        }
    }

    /// 未知のセッショントークンは 401（永続トークンとしても解決できない）。
    @Test func unknownQueryTokenIsUnauthorized() async throws {
        let f = try TestLibraryFixture(name: "ST3", bookCount: 1); defer { f.cleanup() }
        try await makeApp([admin()], f.servedLibrary()).test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries?token=bogus-session", method: .get) { r in
                #expect(r.status == .unauthorized)
            }
        }
    }

    /// 永続トークンをそのままクエリに載せても受けない（401）。
    @Test func grantTokenInQueryIsUnauthorized() async throws {
        let f = try TestLibraryFixture(name: "ST4", bookCount: 1); defer { f.cleanup() }
        try await makeApp([admin()], f.servedLibrary()).test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries?token=ADM", method: .get) { r in
                #expect(r.status == .unauthorized)
            }
        }
    }

    /// セッションの発行自体はヘッダ認証を要求する（クエリ経由での発行は受け付けない）。
    @Test func postSessionRejectsQueryOnlyAuth() async throws {
        let f = try TestLibraryFixture(name: "ST5", bookCount: 1); defer { f.cleanup() }
        try await makeApp([admin()], f.servedLibrary()).test(.router) { client in
            try await client.execute(uri: "/api/v1/session?token=ADM", method: .post) { r in
                #expect(r.status == .unauthorized)
            }
        }
    }
}
