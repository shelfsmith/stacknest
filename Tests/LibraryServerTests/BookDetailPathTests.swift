// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
@testable import LibraryServer
import LibraryServerAPI
import LibraryStore
import AppCore

/// G81: 本の詳細の path は 127.0.0.1 の口（ローカル制御）の admin にだけ返す。共有の口では tier にかかわらず返さない。
@Suite("Book detail path by endpoint")
struct BookDetailPathTests {
    private func decode(_ body: ByteBuffer) throws -> BookDetailDTO {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(BookDetailDTO.self, from: Data(buffer: body))
    }

    private func app(_ lib: ServedLibrary, localControl: Bool, adminTier: Bool) -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: adminTier,
                          enableLocalLibraryControl: localControl),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
    }

    private func getDetail(_ client: some TestClientProtocol, _ lib: ServedLibrary, _ id: Int,
                           token: String) async throws -> (HTTPResponse.Status, BookDetailDTO?, String) {
        try await client.execute(
            uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/detail", method: .get,
            headers: [.authorization: "Bearer \(token)"]
        ) { resp in
            let text = String(buffer: resp.body)
            return (resp.status, resp.status == .ok ? try decode(resp.body) : nil, text)
        }
    }

    @Test func localControlAdminGetsThePath() async throws {
        let fixture = try TestLibraryFixture(name: "LocalPath", bookCount: 0)
        defer { fixture.cleanup() }
        let id = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let stored = try #require(try fixture.db.fetchBook(id: id)?.path)
        let lib = fixture.servedLibrary()
        try await app(lib, localControl: true, adminTier: true).test(.router) { client in
            let (status, detail, _) = try await getDetail(client, lib, id, token: "W")
            #expect(status == .ok)
            #expect(detail?.path == stored)
        }
    }

    @Test func localControlPatchReplyCarriesThePath() async throws {
        let fixture = try TestLibraryFixture(name: "LocalPatch", bookCount: 0)
        defer { fixture.cleanup() }
        let id = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let stored = try #require(try fixture.db.fetchBook(id: id)?.path)
        let lib = fixture.servedLibrary()
        try await app(lib, localControl: true, adminTier: true).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)", method: .patch,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(string: #"{"title":"NEW","clearSeries":false,"clearVolume":false,"clearPageDirection":false}"#)
            ) { resp in
                #expect(resp.status == .ok)
                let detail = try decode(resp.body)
                #expect(detail.path == stored)
            }
        }
    }

    @Test func sharedAdminDoesNotGetThePath() async throws {
        let fixture = try TestLibraryFixture(name: "SharedPath", bookCount: 0)
        defer { fixture.cleanup() }
        let id = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let stored = try #require(try fixture.db.fetchBook(id: id)?.path)
        let lib = fixture.servedLibrary()
        try await app(lib, localControl: false, adminTier: true).test(.router) { client in
            let (status, detail, text) = try await getDetail(client, lib, id, token: "W")
            #expect(status == .ok)
            #expect(detail?.path == nil)
            #expect(!text.contains(stored))
            #expect(detail?.filename == "three_pages.zip")
        }
    }

    @Test func localControlBelowAdminDoesNotGetThePath() async throws {
        let fixture = try TestLibraryFixture(name: "LocalRead", bookCount: 0)
        defer { fixture.cleanup() }
        let id = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let lib = fixture.servedLibrary()
        try await app(lib, localControl: true, adminTier: false).test(.router) { client in
            for token in ["R", "W"] {
                let (status, detail, _) = try await getDetail(client, lib, id, token: token)
                #expect(status == .ok)
                #expect(detail?.path == nil)
            }
        }
    }

    /// グラントのモードの 127.0.0.1 の口（admin のグラントもある形）で、read・edit のグラントには path を返さない。
    @Test func localControlReadAndEditGrantsDoNotGetThePath() async throws {
        let fixture = try TestLibraryFixture(name: "LocalGrants", bookCount: 0)
        defer { fixture.cleanup() }
        let id = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let stored = try #require(try fixture.db.fetchBook(id: id)?.path)
        let lib = fixture.servedLibrary()
        let epoch = Date(timeIntervalSince1970: 0)
        let repo = InMemoryGrantRepository(initial: [
            Grant(id: "r", label: "r", token: "GR", tier: .read, scope: .all, createdAt: epoch),
            Grant(id: "e", label: "e", token: "GE", tier: .edit, scope: .all, createdAt: epoch),
            Grant(id: "a", label: "a", token: "GA", tier: .admin, scope: .all, createdAt: epoch),
        ])
        let app = LibraryServerCore(
            config: .init(port: 0, token: "unused", editToken: nil, apiOnly: true, adminTier: false,
                          grantRepository: repo, enableLocalLibraryControl: true),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            for token in ["GR", "GE"] {
                let (status, detail, text) = try await getDetail(client, lib, id, token: token)
                #expect(status == .ok)
                #expect(detail?.path == nil)
                #expect(!text.contains(stored))
            }
            // 同じ口の admin のグラントには返す（この形で path を載せる設定になっていることの確かめ）。
            let (status, detail, _) = try await getDetail(client, lib, id, token: "GA")
            #expect(status == .ok)
            #expect(detail?.path == stored)
        }
    }
}
