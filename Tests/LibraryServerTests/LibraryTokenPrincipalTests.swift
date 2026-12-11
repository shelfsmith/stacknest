// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// 書庫の鍵は、解錠した grant（主体）に結び付く。別の grant の接続と組で使うと、施錠の 403
/// （`X-Library-Locked: 1`）になり、同じ grant なら通る。固定トークンの口（主体 `legacy`）は今までどおり。
@Suite("Library tokens are bound to the issuing grant")
struct LibraryTokenPrincipalTests {
    private static let epoch = Date(timeIntervalSince1970: 0)
    private static let grants = [
        Grant(id: "ga", label: "a", token: "GA", tier: .read, scope: .all, createdAt: epoch),
        Grant(id: "gb", label: "b", token: "GB", tier: .read, scope: .all, createdAt: epoch),
    ]

    private func makeStore() -> (ViewerTokenStore, () -> Void) {
        let temp = TemporaryDefaults("library-token-principal")
        return (ViewerTokenStore(defaults: temp.defaults), { temp.remove() })
    }

    private func unlock(_ client: some TestClientProtocol, uuid: String, bearer: String) async throws -> String {
        var token = ""
        try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
            headers: [.authorization: "Bearer \(bearer)", .contentType: "application/json"],
            body: .init(string: #"{"password":"pw"}"#)
        ) { r in
            #expect(r.status == .ok)
            token = try JSONDecoder().decode(UnlockReply.self, from: Data(buffer: r.body)).libraryToken
        }
        return token
    }

    private func headers(bearer: String, libraryToken: String) -> HTTPFields {
        [.authorization: "Bearer \(bearer)", .init("X-Library-Token")!: libraryToken]
    }

    // MARK: - 保管

    @Test func storeAcceptsOnlyTheIssuingPrincipal() async throws {
        let store = LibraryTokenStore()
        let t = await store.issueToken(for: "lib1", credential: "H1", principal: "ga")
        #expect(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "ga"))
        #expect(!(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "gb")))
        #expect(!(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "legacy")))
        #expect(await store.credential(for: t, libraryUUID: "lib1", principal: "ga") == "H1")
        #expect(await store.credential(for: t, libraryUUID: "lib1", principal: "gb") == nil)
    }

    @Test func resolverTreatsAnotherPrincipalAsLocked() async throws {
        let fx = try TestLibraryFixture(name: "P0", bookCount: 0, locked: true, password: "pw"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let store = LibraryTokenStore()
        let resolver = LibraryResolver(dataSource: StaticLibraryDataSource(libraries: [lib]), tokenStore: store)
        let credential = try #require(try lib.readLockCredential())
        let token = await store.issueToken(for: lib.uuid, credential: credential, principal: "ga")
        #expect(try await resolver.resolve(uuid: lib.uuid, libraryToken: token, scope: .all, principal: "ga") != nil)
        await #expect(throws: LibraryAccessError.locked) {
            _ = try await resolver.resolve(uuid: lib.uuid, libraryToken: token, scope: .all, principal: "gb")
        }
    }

    // MARK: - HTTP

    /// grant A で解錠した鍵を grant B の接続で使うと、本・書庫の道・本の鍵の発行のどれも施錠の 403。
    @Test func tokenFromAnotherGrantIsTreatedAsLocked() async throws {
        let fx = try TestLibraryFixture(name: "P1", bookCount: 0, locked: true, password: "pw"); defer { fx.cleanup() }
        let (id, _) = try fx.addFolderBook(imageCount: 1)
        let lib = fx.servedLibrary()
        let (store, done) = makeStore(); defer { done() }
        let grants = Self.grants
        let app = LibraryServerCore(
            config: .init(port: 0, token: "unused", grantsProvider: { grants }, viewerTokens: store),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            let tokenA = try await unlock(client, uuid: lib.uuid, bearer: "GA")
            let crossed = headers(bearer: "GB", libraryToken: tokenA)
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/detail", method: .get,
                                     headers: crossed) { r in
                #expect(r.status == .forbidden)
                #expect(r.headers[.init("X-Library-Locked")!] == "1")
            }
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books", method: .get,
                                     headers: crossed) { r in
                #expect(r.status == .forbidden)
                #expect(r.headers[.init("X-Library-Locked")!] == "1")
            }
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/viewer-token", method: .post,
                                     headers: crossed) { r in
                #expect(r.status == .forbidden)
                #expect(r.headers[.init("X-Library-Locked")!] == "1")
            }
        }
        #expect(store.allRecords().isEmpty)
    }

    /// 同じ grant の接続なら、同じ 3 つの道が通る（回帰）。
    @Test func tokenFromTheSameGrantIsAccepted() async throws {
        let fx = try TestLibraryFixture(name: "P2", bookCount: 0, locked: true, password: "pw"); defer { fx.cleanup() }
        let (id, _) = try fx.addFolderBook(imageCount: 1)
        let lib = fx.servedLibrary()
        let (store, done) = makeStore(); defer { done() }
        let grants = Self.grants
        let app = LibraryServerCore(
            config: .init(port: 0, token: "unused", grantsProvider: { grants }, viewerTokens: store),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            let tokenB = try await unlock(client, uuid: lib.uuid, bearer: "GB")
            let same = headers(bearer: "GB", libraryToken: tokenB)
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/detail", method: .get,
                                     headers: same) { r in
                #expect(r.status == .ok)
            }
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books", method: .get,
                                     headers: same) { r in
                #expect(r.status == .ok)
            }
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/viewer-token", method: .post,
                                     headers: same) { r in
                #expect(r.status == .ok)
            }
        }
        #expect(store.allRecords().count == 1)
    }

    /// 固定トークンの接続（主体 `legacy`）で解錠した鍵は、同じ接続で今までどおり通る（回帰）。
    @Test func fixedTokenConnectionKeepsWorking() async throws {
        let fx = try TestLibraryFixture(name: "P3", bookCount: 0, locked: true, password: "pw"); defer { fx.cleanup() }
        let (id, _) = try fx.addFolderBook(imageCount: 1)
        let lib = fx.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            let token = try await unlock(client, uuid: lib.uuid, bearer: "tk")
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/detail", method: .get,
                                     headers: headers(bearer: "tk", libraryToken: token)) { r in
                #expect(r.status == .ok)
            }
        }
    }
}
