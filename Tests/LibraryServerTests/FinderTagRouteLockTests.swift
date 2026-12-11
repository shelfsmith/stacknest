// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import HTTPTypes
import AppCore
import LibraryServerAPI
@testable import LibraryServer

/// `/local/libraries/:uuid/finder-tags` の 3 本（GET・PUT・resync）と `rename-files` も、`/api/v1` と同じ施錠の門を通る。
/// 施錠した書庫では書庫の鍵（`X-Library-Token`）が無ければ 403＋`X-Library-Locked: 1` で受け口に届かない。
@Suite("Finder タグの道と書庫の施錠")
struct FinderTagRouteLockTests {
    private static let lockedHeader = HTTPField.Name("X-Library-Locked")!
    private static let tokenHeader = HTTPField.Name("X-Library-Token")!
    private static let password = "pw-finder"

    /// 受け口が呼ばれた回数（名前ごと）。
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func hit(_ name: String) { lock.withLock { counts[name, default: 0] += 1 } }
        func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
        var total: Int { lock.withLock { counts.values.reduce(0, +) } }
    }

    /// 道・メソッド・本文・受け口の名前。
    struct Route: Sendable, CustomStringConvertible {
        let suffix: String
        let method: HTTPRequest.Method
        let body: String?
        let hook: String
        var description: String { "\(method.rawValue) \(suffix)" }
    }

    static let routes: [Route] = [
        Route(suffix: "finder-tags", method: .get, body: nil, hook: "get"),
        Route(suffix: "finder-tags", method: .put, body: #"{"field":"genre"}"#, hook: "put"),
        Route(suffix: "finder-tags/resync", method: .post, body: nil, hook: "resync"),
        Route(suffix: "rename-files", method: .post, body: #"{"ids":[1],"apply":false}"#, hook: "rename"),
    ]

    private func makeCore(libraries: [ServedLibrary], calls: Calls,
                          grantRepository: InMemoryGrantRepository? = nil) -> LibraryServerCore {
        LibraryServerCore(
            config: .init(
                port: 0, token: "R", editToken: "W", adminTier: true,
                grantRepository: grantRepository,
                enableLocalLibraryControl: true,
                finderTagSyncStatus: { _ in
                    calls.hit("get"); return FinderTagSyncStatusReply(field: "genre", running: false, locked: false)
                },
                resyncFinderTags: { _ in calls.hit("resync"); return FinderTagResyncReply(status: "started") },
                setFinderTagSyncField: { _, field in
                    calls.hit("put"); return FinderTagSyncStatusReply(field: field, running: false, locked: false)
                },
                renameFiles: { _, _ in calls.hit("rename"); return RenameFilesReply(status: "ok") }),
            dataSource: StaticLibraryDataSource(libraries: libraries))
    }

    private func headers(bearer: String, libraryToken: String?, json: Bool) -> HTTPFields {
        var h: HTTPFields = [.authorization: "Bearer \(bearer)"]
        if json { h[.contentType] = "application/json" }
        if let libraryToken { h[Self.tokenHeader] = libraryToken }
        return h
    }

    @Test("施錠した書庫で書庫の鍵が無ければ 403＋X-Library-Locked、受け口に届かない", arguments: routes)
    func lockedWithoutTokenIsRejected(route: Route) async throws {
        let fixture = try TestLibraryFixture(name: "FTLocked", bookCount: 0, locked: true, password: Self.password)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let calls = Calls()
        try await makeCore(libraries: [lib], calls: calls).buildApplication().test(.router) { client in
            try await client.execute(
                uri: "/local/libraries/\(lib.uuid)/\(route.suffix)", method: route.method,
                headers: headers(bearer: "W", libraryToken: nil, json: route.body != nil),
                body: route.body.map { ByteBuffer(string: $0) }
            ) { resp in
                #expect(resp.status == .forbidden)
                #expect(resp.headers[Self.lockedHeader] == "1")
            }
            // 別の書庫の鍵・でたらめな鍵も同じ。
            try await client.execute(
                uri: "/local/libraries/\(lib.uuid)/\(route.suffix)", method: route.method,
                headers: headers(bearer: "W", libraryToken: "not-a-token", json: route.body != nil),
                body: route.body.map { ByteBuffer(string: $0) }
            ) { resp in
                #expect(resp.status == .forbidden)
                #expect(resp.headers[Self.lockedHeader] == "1")
            }
        }
        #expect(calls.total == 0, "\(route): 施錠の門を抜けて受け口まで届いた")
    }

    @Test("施錠した書庫でも書庫の鍵があれば通る", arguments: routes)
    func lockedWithTokenIsAllowed(route: Route) async throws {
        let fixture = try TestLibraryFixture(name: "FTLockedOK", bookCount: 0, locked: true, password: Self.password)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let calls = Calls()
        try await makeCore(libraries: [lib], calls: calls).buildApplication().test(.router) { client in
            var libraryToken = ""
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/unlock", method: .post,
                headers: headers(bearer: "W", libraryToken: nil, json: true),
                body: ByteBuffer(string: #"{"password":"\#(Self.password)"}"#)
            ) { resp in
                #expect(resp.status == .ok)
                struct R: Decodable { let libraryToken: String }
                libraryToken = try JSONDecoder().decode(R.self, from: Data(buffer: resp.body)).libraryToken
            }
            try await client.execute(
                uri: "/local/libraries/\(lib.uuid)/\(route.suffix)", method: route.method,
                headers: headers(bearer: "W", libraryToken: libraryToken, json: route.body != nil),
                body: route.body.map { ByteBuffer(string: $0) }
            ) { resp in
                #expect(resp.status == .ok)
                #expect(resp.headers[Self.lockedHeader] == nil)
            }
        }
        #expect(calls.count(route.hook) == 1)
        #expect(calls.total == 1)
    }

    @Test("施錠していない書庫は書庫の鍵なしで通る（回帰）", arguments: routes)
    func unlockedLibraryNeedsNoToken(route: Route) async throws {
        let fixture = try TestLibraryFixture(name: "FTOpen", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let calls = Calls()
        try await makeCore(libraries: [lib], calls: calls).buildApplication().test(.router) { client in
            try await client.execute(
                uri: "/local/libraries/\(lib.uuid)/\(route.suffix)", method: route.method,
                headers: headers(bearer: "W", libraryToken: nil, json: route.body != nil),
                body: route.body.map { ByteBuffer(string: $0) }
            ) { resp in #expect(resp.status == .ok) }
        }
        #expect(calls.count(route.hook) == 1)
    }

    @Test("グラントの scope の外の書庫は 404、受け口に届かない", arguments: routes)
    func outOfScopeLibraryIsNotFound(route: Route) async throws {
        let fixture = try TestLibraryFixture(name: "FTScope", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let calls = Calls()
        let repo = InMemoryGrantRepository(initial: [
            Grant(id: "ft-one", label: "one", token: "FT-ONE", tier: .admin,
                  scope: .libraries(["00000000-0000-4000-8000-0000000000f7"]),
                  createdAt: Date(timeIntervalSince1970: 0)),
        ])
        try await makeCore(libraries: [lib], calls: calls, grantRepository: repo)
            .buildApplication().test(.router) { client in
                try await client.execute(
                    uri: "/local/libraries/\(lib.uuid)/\(route.suffix)", method: route.method,
                    headers: headers(bearer: "FT-ONE", libraryToken: nil, json: route.body != nil),
                    body: route.body.map { ByteBuffer(string: $0) }
                ) { resp in #expect(resp.status == .notFound) }
            }
        #expect(calls.total == 0, "\(route): scope の外の書庫で受け口まで届いた")
    }
}
