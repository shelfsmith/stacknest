// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// grant の作成・更新の本文の scope は、`{}`（全書庫）か `{"libraries":[...]}` だけを受ける。
/// ほかのキー・`libraries` の null は 400。保存済みの grant の読み方（`GrantScope` の Codable）は変えない。
@Suite("Grant requests read the scope strictly")
struct GrantScopeRequestParsingTests {
    private static let epoch = Date(timeIntervalSince1970: 0)
    private func admin() -> Grant {
        Grant(id: "adm", label: "admin", token: "ADM", tier: .admin, scope: .all, createdAt: Self.epoch)
    }
    private func target() -> Grant {
        Grant(id: "t", label: "t", token: "TGT", tier: .read, scope: .libraries(["L1"]), createdAt: Self.epoch)
    }
    private func makeApp(_ repo: InMemoryGrantRepository) -> some ApplicationProtocol {
        LibraryServerCore(config: .init(port: 0, token: "u", editToken: nil, grantRepository: repo),
                          dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
    }
    private static let jsonHeaders: HTTPFields = [.authorization: "Bearer ADM", .contentType: "application/json"]

    static let rejectedScopes = [
        #"{"library":["x"]}"#,
        #"{"libraries":null}"#,
        #"{"libraries":["x"],"extra":1}"#,
    ]

    @Test(arguments: rejectedScopes)
    func createRejectsScopeWithOtherKeysOrNull(_ scope: String) async throws {
        let repo = InMemoryGrantRepository(initial: [admin()])
        try await makeApp(repo).test(.router) { client in
            let body = #"{"label":"x","tier":"read","scope":\#(scope)}"#
            try await client.execute(uri: "/api/v1/grants", method: .post, headers: Self.jsonHeaders,
                                     body: ByteBuffer(string: body)) { r in
                #expect(r.status == .badRequest)
            }
        }
        #expect(repo.all().map(\.id) == ["adm"])
    }

    @Test(arguments: rejectedScopes)
    func updateRejectsScopeWithOtherKeysOrNull(_ scope: String) async throws {
        let repo = InMemoryGrantRepository(initial: [admin(), target()])
        try await makeApp(repo).test(.router) { client in
            let body = #"{"scope":\#(scope)}"#
            try await client.execute(uri: "/api/v1/grants/t", method: .patch, headers: Self.jsonHeaders,
                                     body: ByteBuffer(string: body)) { r in
                #expect(r.status == .badRequest)
            }
        }
        #expect(repo.all().first { $0.id == "t" }?.scope == .libraries(["L1"]))
    }

    // 回帰: `{}` は全書庫のまま。
    @Test func createAcceptsEmptyObjectAsAllLibraries() async throws {
        let repo = InMemoryGrantRepository(initial: [admin()])
        try await makeApp(repo).test(.router) { client in
            let body = #"{"label":"x","tier":"read","scope":{}}"#
            try await client.execute(uri: "/api/v1/grants", method: .post, headers: Self.jsonHeaders,
                                     body: ByteBuffer(string: body)) { r in
                #expect(r.status == .ok)
                let dto = try JSONDecoder().decode(GrantDTO.self, from: r.body)
                #expect(dto.scope == .all)
            }
        }
    }

    // 回帰: `{}` は全書庫・`libraries` の配列はその書庫・scope を省けば変えない。
    @Test func updateAcceptsEmptyObjectLibrariesAndOmittedScope() async throws {
        let repo = InMemoryGrantRepository(initial: [admin(), target()])
        try await makeApp(repo).test(.router) { client in
            for (body, expected) in [(#"{"scope":{}}"#, GrantScope.all),
                                     (#"{"scope":{"libraries":["L2"]}}"#, .libraries(["L2"])),
                                     (#"{"label":"renamed"}"#, .libraries(["L2"])),
                                     (#"{"scope":null}"#, .libraries(["L2"]))] {
                try await client.execute(uri: "/api/v1/grants/t", method: .patch, headers: Self.jsonHeaders,
                                         body: ByteBuffer(string: body)) { r in
                    #expect(r.status == .ok)
                    let dto = try JSONDecoder().decode(GrantSummaryDTO.self, from: r.body)
                    #expect(dto.scope == expected)
                }
            }
        }
    }

    // MARK: - 読み手そのもの

    private struct Probe: Decodable {
        let scope: GrantScope
        init(from decoder: any Decoder) throws { scope = try decodeStrictGrantScope(from: decoder) }
    }
    private func decode(_ json: String) throws -> GrantScope {
        try JSONDecoder().decode(Probe.self, from: Data(json.utf8)).scope
    }

    @Test func strictReaderAcceptsTheTwoShapes() throws {
        #expect(try decode("{}") == .all)
        #expect(try decode(#"{"libraries":[]}"#) == .libraries([]))
        #expect(try decode(#"{"libraries":["a","b"]}"#) == .libraries(["a", "b"]))
    }

    @Test(arguments: rejectedScopes + [#"{"libraries":"a"}"#, #"[]"#, #""all""#, "null"])
    func strictReaderRejectsOtherShapes(_ json: String) {
        #expect(throws: DecodingError.self) { _ = try decode(json) }
    }

    // 回帰: 保存の読み方は緩いまま（`{}` は全書庫・未知のキーで読めなくならない）。
    @Test func storedScopeDecodingIsUnchanged() throws {
        #expect(try JSONDecoder().decode(GrantScope.self, from: Data("{}".utf8)) == .all)
        #expect(try JSONDecoder().decode(GrantScope.self, from: Data(#"{"libraries":["a"]}"#.utf8)) == .libraries(["a"]))
        #expect(try JSONDecoder().decode(GrantScope.self, from: Data(#"{"other":1}"#.utf8)) == .all)
    }
}
