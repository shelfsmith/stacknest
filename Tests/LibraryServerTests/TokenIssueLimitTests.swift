// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// 短命の鍵（セッションの鍵・書庫の鍵）は、単位ごとに持てる数に上限がある。
/// 上限を超えて出すと、その単位でいちばん古い鍵から無効になる。別の単位の鍵は残る。
@Suite("Outstanding short-lived tokens are capped")
struct TokenIssueLimitTests {

    // MARK: - セッションの鍵

    @Test func sessionCapIs128PerGrant() {
        #expect(SessionTokenStore.maxTokensPerGrant == 128)
    }

    @Test func sessionIssueBeyondCapDropsTheOldestOfThatGrant() async {
        let store = SessionTokenStore(ttl: .seconds(600))
        let cap = SessionTokenStore.maxTokensPerGrant
        var issued: [String] = []
        for _ in 0..<cap { issued.append(await store.issue(grantToken: "GA", grantID: "ga")) }
        #expect(await store.resolve(issued[0]) == "GA")
        issued.append(await store.issue(grantToken: "GA", grantID: "ga"))
        #expect(await store.resolve(issued[0]) == nil)
        #expect(await store.resolve(issued[1]) == "GA")
        #expect(await store.resolve(issued[cap]) == "GA")
    }

    @Test func sessionTokensOfAnotherGrantAreKept() async {
        let store = SessionTokenStore(ttl: .seconds(600))
        let other = await store.issue(grantToken: "GB", grantID: "gb")
        for _ in 0...SessionTokenStore.maxTokensPerGrant {
            _ = await store.issue(grantToken: "GA", grantID: "ga")
        }
        #expect(await store.resolve(other) == "GB")
    }

    /// 固定トークンの接続（どれも `legacy`）は、どの固定トークンかで分けて数える。
    @Test func fixedTokenSessionsAreCountedPerToken() async {
        let store = SessionTokenStore(ttl: .seconds(600))
        let fromEdit = await store.issue(grantToken: "EDIT", grantID: "legacy")
        var fromRead: [String] = []
        for _ in 0...SessionTokenStore.maxTokensPerGrant {
            fromRead.append(await store.issue(grantToken: "READ", grantID: "legacy"))
        }
        #expect(await store.resolve(fromEdit) == "EDIT")
        #expect(await store.resolve(fromRead[0]) == nil)
        #expect(await store.resolve(fromRead[1]) == "READ")
    }

    /// 組の名前に鍵の平文を使わない。grant の id と固定トークンの組は混ざらない。
    @Test func sessionBucketDoesNotContainTheToken() {
        let fixed = SessionTokenStore.bucket(grantToken: "SECRET-READ", grantID: "legacy")
        #expect(!fixed.contains("SECRET-READ"))
        #expect(fixed != SessionTokenStore.bucket(grantToken: "SECRET-EDIT", grantID: "legacy"))
        #expect(SessionTokenStore.bucket(grantToken: "X", grantID: "ga")
                == SessionTokenStore.bucket(grantToken: "Y", grantID: "ga"))
        #expect(SessionTokenStore.bucket(grantToken: "X", grantID: "legacy")
                != SessionTokenStore.bucket(grantToken: "X", grantID: "ga"))
    }

    /// `POST /api/v1/session` は、接続の grant ごとに数える。
    @Test func sessionEndpointCountsPerConnectionGrant() async throws {
        let epoch = Date(timeIntervalSince1970: 0)
        let grants = [
            Grant(id: "ga", label: "a", token: "GA", tier: .read, scope: .all, createdAt: epoch),
            Grant(id: "gb", label: "b", token: "GB", tier: .read, scope: .all, createdAt: epoch),
        ]
        let f = try TestLibraryFixture(name: "CAP1", bookCount: 1); defer { f.cleanup() }
        let core = LibraryServerCore(config: .init(port: 0, token: "u", editToken: nil, grantsProvider: { grants }),
                                     dataSource: StaticLibraryDataSource(libraries: [f.servedLibrary()]))
        let (fromB, fromA) = try await core.buildApplication().test(.router) { client in
            func issue(_ bearer: String) async throws -> String {
                var token = ""
                try await client.execute(uri: "/api/v1/session", method: .post,
                                         headers: [.authorization: "Bearer \(bearer)"]) { r in
                    #expect(r.status == .ok)
                    token = try JSONDecoder().decode(SessionReply.self, from: r.body).sessionToken
                }
                return token
            }
            let b = try await issue("GB")
            var a: [String] = []
            for _ in 0...SessionTokenStore.maxTokensPerGrant { a.append(try await issue("GA")) }
            return (b, a)
        }
        #expect(await core.sessionTokenStore.resolve(fromB) == "GB")
        #expect(await core.sessionTokenStore.resolve(fromA[0]) == nil)
        #expect(await core.sessionTokenStore.resolve(try #require(fromA.last)) == "GA")
    }

    // MARK: - 本の鍵の発行者の組

    /// 固定トークンで出した本の鍵は、提示したトークンごとの組を記録する（グラントで出したものは記録しない）。
    @Test func viewerTokenIssuanceRecordsTheFixedTokenBucket() async throws {
        let epoch = Date(timeIntervalSince1970: 0)
        let grants = [Grant(id: "ga", label: "a", token: "GA", tier: .read, scope: .all, createdAt: epoch)]
        let fx = try TestLibraryFixture(name: "CAP2", bookCount: 0); defer { fx.cleanup() }
        let (bookID, _) = try fx.addFolderBook(imageCount: 1)
        let lib = fx.servedLibrary()
        let temp = TemporaryDefaults("viewer-token-issuer-bucket"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        func issue(_ config: LibraryServerConfig, _ bearers: [String]) async throws {
            let app = LibraryServerCore(config: config, dataSource: StaticLibraryDataSource(libraries: [lib]))
                .buildApplication()
            try await app.test(.router) { client in
                for bearer in bearers {
                    try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/viewer-token",
                                             method: .post, headers: [.authorization: "Bearer \(bearer)"]) { r in
                        #expect(r.status == .ok)
                    }
                }
            }
        }
        // Fixed tokens are accepted only without grants; grants use a separate server.
        try await issue(.init(port: 0, token: "RD-FIXED", editToken: "ED-FIXED", viewerTokens: store),
                        ["RD-FIXED", "ED-FIXED"])
        try await issue(.init(port: 0, token: "unused", grantsProvider: { grants }, viewerTokens: store), ["GA"])
        let records = store.allRecords()
        try #require(records.count == 3)
        #expect(records[0].issuerBucket == ViewerTokenStore.fixedTokenBucket("RD-FIXED"))
        #expect(records[1].issuerBucket == ViewerTokenStore.fixedTokenBucket("ED-FIXED"))
        #expect(records[0].issuerBucket != records[1].issuerBucket)
        #expect(records[2].issuerBucket == nil)
        #expect(records[2].issuedByGrantID == "ga")
        for r in records { #expect(!(r.issuerBucket ?? "").contains("FIXED")) }
        #expect(ViewerTokenStore.fixedTokenBucket("RD-FIXED")
                == SessionTokenStore.bucket(grantToken: "RD-FIXED", grantID: "legacy"))
    }

    // MARK: - 書庫の鍵

    @Test func libraryCapIs128PerPrincipalAndLibrary() {
        #expect(LibraryTokenStore.maxTokensPerPrincipalAndLibrary == 128)
    }

    @Test func libraryIssueBeyondCapDropsTheOldest() async {
        let store = LibraryTokenStore()
        let cap = LibraryTokenStore.maxTokensPerPrincipalAndLibrary
        var issued: [String] = []
        for _ in 0..<cap { issued.append(await store.issueToken(for: "lib1", credential: "H1", principal: "ga")) }
        #expect(await store.isValid(issued[0], for: "lib1", currentCredential: "H1", principal: "ga"))
        issued.append(await store.issueToken(for: "lib1", credential: "H1", principal: "ga"))
        #expect(!(await store.isValid(issued[0], for: "lib1", currentCredential: "H1", principal: "ga")))
        #expect(await store.isValid(issued[1], for: "lib1", currentCredential: "H1", principal: "ga"))
        #expect(await store.isValid(issued[cap], for: "lib1", currentCredential: "H1", principal: "ga"))
    }

    @Test func libraryTokensOfAnotherPrincipalOrLibraryAreKept() async {
        let store = LibraryTokenStore()
        let otherPrincipal = await store.issueToken(for: "lib1", credential: "H1", principal: "gb")
        let otherLibrary = await store.issueToken(for: "lib2", credential: "H2", principal: "ga")
        for _ in 0...LibraryTokenStore.maxTokensPerPrincipalAndLibrary {
            _ = await store.issueToken(for: "lib1", credential: "H1", principal: "ga")
        }
        #expect(await store.isValid(otherPrincipal, for: "lib1", currentCredential: "H1", principal: "gb"))
        #expect(await store.isValid(otherLibrary, for: "lib2", currentCredential: "H2", principal: "ga"))
    }
}
