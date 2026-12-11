// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
import AppCore
@testable import LibraryServer

/// グラントの鍵を返すのは作成の応答だけ。一覧と更新の応答には鍵の欄そのものが無い。
/// 共有の口と 127.0.0.1 の口（ローカル制御）の両方で確かめる。
@Suite("Grant keys only in the create response")
struct GrantKeyOmissionTests {
    private static let adminKey = "ADMKEY1"
    private static let otherKey = "OTHERKEY2"

    private func makeApp(local: Bool, _ lib: ServedLibrary) -> some ApplicationProtocol {
        let repo = InMemoryGrantRepository(initial: [
            Grant(id: "adm", label: "a", token: Self.adminKey, tier: .admin, scope: .all,
                  createdAt: Date(timeIntervalSince1970: 0)),
            Grant(id: "g2", label: "b", token: Self.otherKey, tier: .read, scope: .libraries([lib.uuid]),
                  createdAt: Date(timeIntervalSince1970: 0)),
        ])
        return LibraryServerCore(
            config: .init(port: 0, token: "u", editToken: nil, grantRepository: repo,
                          enableLocalLibraryControl: local),
            dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
    }

    private func send(_ client: some TestClientProtocol, _ method: HTTPRequest.Method, _ uri: String,
                      body: String? = nil) async throws -> (HTTPResponse.Status, String) {
        try await client.execute(
            uri: uri, method: method,
            headers: [.authorization: "Bearer \(Self.adminKey)", .contentType: "application/json"],
            body: body.map { ByteBuffer(string: $0) }
        ) { r in (r.status, String(decoding: Data(buffer: r.body), as: UTF8.self)) }
    }

    @Test(arguments: [false, true])
    func listResponseHasNoKeyField(local: Bool) async throws {
        let f = try TestLibraryFixture(name: "GKO1", bookCount: 0); defer { f.cleanup() }
        try await makeApp(local: local, f.servedLibrary()).test(.router) { client in
            let (status, text) = try await send(client, .get, "/api/v1/grants")
            #expect(status == .ok)
            #expect(!text.contains("\"token\""))
            #expect(!text.contains(Self.adminKey))
            #expect(!text.contains(Self.otherKey))
            // The list still carries the identifying fields.
            let items = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] ?? []
            #expect(Set(items.compactMap { $0["id"] as? String }) == ["adm", "g2"])
            #expect(items.allSatisfy { Set($0.keys) == ["id", "label", "tier", "scope"] })
        }
    }

    @Test(arguments: [false, true])
    func updateResponseHasNoKeyField(local: Bool) async throws {
        let f = try TestLibraryFixture(name: "GKO2", bookCount: 0); defer { f.cleanup() }
        try await makeApp(local: local, f.servedLibrary()).test(.router) { client in
            let (status, text) = try await send(client, .patch, "/api/v1/grants/g2", body: #"{"label":"renamed"}"#)
            #expect(status == .ok)
            #expect(!text.contains("\"token\""))
            #expect(!text.contains(Self.otherKey))
            let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
            #expect(obj["id"] as? String == "g2")
            #expect(obj["label"] as? String == "renamed")
            #expect(Set(obj.keys) == ["id", "label", "tier", "scope"])
        }
    }

    @Test(arguments: [false, true])
    func createResponseStillHasKey(local: Bool) async throws {
        let f = try TestLibraryFixture(name: "GKO3", bookCount: 0); defer { f.cleanup() }
        try await makeApp(local: local, f.servedLibrary()).test(.router) { client in
            let (status, text) = try await send(client, .post, "/api/v1/grants",
                                                body: #"{"label":"c","tier":"read","scope":{"all":{}}}"#)
            #expect(status == .ok)
            #expect(text.contains("\"token\""))
            let dto = try JSONDecoder().decode(GrantDTO.self, from: Data(text.utf8))
            #expect(!dto.token.isEmpty)
        }
    }
}
