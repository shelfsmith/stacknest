// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
@testable import LibraryServer

/// Book counts and maintenance numbers for libraries that have a lock set.
/// An endpoint with `hidesLockedLibraryCounts` returns 0 for them (whether or not the request
/// carries a library token); an endpoint without it keeps the real numbers.
@Suite("Counts of locked libraries")
struct LockedLibraryCountsTests {
    private struct UnlockReplyBody: Decodable { let libraryToken: String }

    /// The library list shape of 0.18.2 clients: `bookCount` is not optional.
    private struct LegacyLibraryDTO: Decodable {
        let id: String
        let name: String
        let locked: Bool
        let bookCount: Int
    }

    private func makeCore(_ libs: [ServedLibrary], hides: Bool? = nil) -> LibraryServerCore {
        let config: LibraryServerConfig
        if let hides {
            config = .init(port: 0, token: "tk", hidesLockedLibraryCounts: hides)
        } else {
            config = .init(port: 0, token: "tk")
        }
        return LibraryServerCore(config: config, dataSource: StaticLibraryDataSource(libraries: libs))
    }

    private func listLibraries(_ client: some TestClientProtocol,
                               libraryToken: String? = nil) async throws -> [LibraryDTO] {
        var headers: HTTPFields = [.authorization: "Bearer tk"]
        if let libraryToken { headers[.init("X-Library-Token")!] = libraryToken }
        return try await client.execute(uri: "/api/v1/libraries", method: .get, headers: headers) { r in
            #expect(r.status == .ok)
            return try JSONDecoder().decode([LibraryDTO].self, from: Data(buffer: r.body))
        }
    }

    @Test func defaultConfigHidesCounts() {
        #expect(LibraryServerConfig(port: 0, token: "tk").hidesLockedLibraryCounts == true)
    }

    @Test func lockedLibraryCountIsZeroEvenWithLibraryToken() async throws {
        let locked = try TestLibraryFixture(name: "LC-1", bookCount: 3, locked: true, password: "pw"); defer { locked.cleanup() }
        let open = try TestLibraryFixture(name: "LC-2", bookCount: 2); defer { open.cleanup() }
        let a = locked.servedLibrary(), b = open.servedLibrary()
        try await makeCore([a, b], hides: true).buildApplication().test(.router) { client in
            let plain = try await listLibraries(client)
            #expect(plain.first { $0.id == a.uuid }?.bookCount == 0)
            #expect(plain.first { $0.id == a.uuid }?.locked == true)
            #expect(plain.first { $0.id == a.uuid }?.name == a.name)
            #expect(plain.first { $0.id == b.uuid }?.bookCount == 2)

            let token = try await client.execute(uri: "/api/v1/libraries/\(a.uuid)/unlock", method: .post,
                                                 headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                                                 body: .init(string: #"{"password":"pw"}"#)) { r in
                try JSONDecoder().decode(UnlockReplyBody.self, from: Data(buffer: r.body)).libraryToken
            }
            let unlocked = try await listLibraries(client, libraryToken: token)
            #expect(unlocked.first { $0.id == a.uuid }?.bookCount == 0)
        }
    }

    @Test func endpointWithoutHidingKeepsCounts() async throws {
        let locked = try TestLibraryFixture(name: "LC-3", bookCount: 3, locked: true, password: "pw"); defer { locked.cleanup() }
        let a = locked.servedLibrary()
        try await makeCore([a], hides: false).buildApplication().test(.router) { client in
            let libs = try await listLibraries(client)
            #expect(libs.first { $0.id == a.uuid }?.bookCount == 3)
            #expect(libs.first { $0.id == a.uuid }?.locked == true)
        }
    }

    /// Regression: clients of 0.18.2 decode the list with a non-optional `bookCount`.
    @Test func listDecodesWithLegacyClientShape() async throws {
        let locked = try TestLibraryFixture(name: "LC-4", bookCount: 3, locked: true, password: "pw"); defer { locked.cleanup() }
        let open = try TestLibraryFixture(name: "LC-5", bookCount: 1); defer { open.cleanup() }
        try await makeCore([locked.servedLibrary(), open.servedLibrary()]).buildApplication().test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries", method: .get, headers: [.authorization: "Bearer tk"]) { r in
                let libs = try JSONDecoder().decode([LegacyLibraryDTO].self, from: Data(buffer: r.body))
                #expect(libs.count == 2)
                #expect(libs.contains { $0.locked })
            }
        }
    }

    // MARK: - Maintenance events

    private func receive(_ core: LibraryServerCore, publishing events: [LiveEvent]) async -> [LiveEvent] {
        let sub = await core.eventHub.subscribe(scope: .all)
        for e in events { await core.eventHub.publish(e) }
        var it = sub.stream.makeAsyncIterator()
        var out: [LiveEvent] = []
        for _ in events { if let e = await it.next() { out.append(e) } }
        await core.eventHub.unsubscribe(sub.id)
        return out
    }

    @Test func lockedLibraryMaintenanceNumbersAreZeroed() async throws {
        let locked = try TestLibraryFixture(name: "LC-6", bookCount: 1, locked: true, password: "pw"); defer { locked.cleanup() }
        let a = locked.servedLibrary()
        let got = await receive(makeCore([a], hides: true), publishing: [
            .maintenanceProgress(library: a.uuid, job: "complete-metadata", done: 4, total: 9),
            .maintenanceFinished(library: a.uuid, job: "complete-metadata", outcome: "done", count: 9),
        ])
        #expect(got == [
            .maintenanceProgress(library: a.uuid, job: "complete-metadata", done: 0, total: 0),
            .maintenanceFinished(library: a.uuid, job: "complete-metadata", outcome: "done", count: 0),
        ])
    }

    @Test func unlockedLibraryMaintenanceNumbersStay() async throws {
        let open = try TestLibraryFixture(name: "LC-7", bookCount: 1); defer { open.cleanup() }
        let b = open.servedLibrary()
        let events: [LiveEvent] = [
            .maintenanceProgress(library: b.uuid, job: "compress-covers", done: 2, total: 5),
            .maintenanceFinished(library: b.uuid, job: "compress-covers", outcome: "cancelled", count: 2),
        ]
        #expect(await receive(makeCore([b], hides: true), publishing: events) == events)
    }

    @Test func endpointWithoutHidingKeepsMaintenanceNumbers() async throws {
        let locked = try TestLibraryFixture(name: "LC-8", bookCount: 1, locked: true, password: "pw"); defer { locked.cleanup() }
        let a = locked.servedLibrary()
        let events: [LiveEvent] = [
            .maintenanceProgress(library: a.uuid, job: "complete-metadata", done: 4, total: 9),
            .maintenanceFinished(library: a.uuid, job: "complete-metadata", outcome: "done", count: 9),
        ]
        #expect(await receive(makeCore([a], hides: false), publishing: events) == events)
    }
}
