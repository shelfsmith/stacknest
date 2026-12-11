// SPDX-License-Identifier: MIT
import Testing
import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import NIOEmbedded
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// 本文を 1 つだけ流す列。最初の読み出しで `onFirstRead` を待ってから本文を返す。
/// 本文を読んでいる途中に別の処理（grant の削除）を挟むために使う。
private struct HookedBody: AsyncSequence, Sendable {
    typealias Element = ByteBuffer
    let buffer: ByteBuffer
    let onFirstRead: @Sendable () async -> Void

    struct AsyncIterator: AsyncIteratorProtocol {
        let buffer: ByteBuffer
        let onFirstRead: @Sendable () async -> Void
        var done = false
        mutating func next() async throws -> ByteBuffer? {
            guard !done else { return nil }
            done = true
            await onFirstRead()
            return buffer
        }
    }

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(buffer: buffer, onFirstRead: onFirstRead) }
}

/// 使い捨ての UserDefaults の領域（`.standard` には書かない）。
private final class ScratchDefaults: @unchecked Sendable {
    let name = "stacknest.tests.grant-update.\(UUID().uuidString)"
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: name)! }
    func cleanup() { defaults.removePersistentDomain(forName: name) }
}

/// grant の更新は 1 つの錠の中で「読む・確かめる・書く」を行い、本文を読んでいる間に消えた grant を
/// PATCH が作り直さない。
@Suite("Serialize grant updates")
struct GrantUpdateSerializationTests {

    private static let epoch = Date(timeIntervalSince1970: 0)
    private static func admin() -> Grant {
        Grant(id: "adm", label: "admin", token: "ADM", tier: .admin, scope: .all, createdAt: epoch)
    }
    private static func target() -> Grant {
        Grant(id: "tgt", label: "before", token: "TGT", tier: .read, scope: .all, createdAt: epoch)
    }

    private enum RepoKind: String, CaseIterable, Sendable { case inMemory, userDefaults }

    /// 試験用の repository を作る（UserDefaults 版は使い捨ての領域）。
    private static func makeRepo(_ kind: RepoKind, initial: [Grant]) -> (any GrantRepository, () -> Void) {
        switch kind {
        case .inMemory:
            return (InMemoryGrantRepository(initial: initial), {})
        case .userDefaults:
            let scratch = ScratchDefaults()
            let repo = UserDefaultsGrantRepository(defaults: scratch.defaults)
            for g in initial { repo.upsert(g) }
            return (repo, { scratch.cleanup() })
        }
    }

    /// 手で組んだ PATCH を router の responder に通し、状態を返す。
    private static func patch(_ repo: any GrantRepository, id: String, token: String, json: String,
                              onFirstRead: @escaping @Sendable () async -> Void = {}) async throws -> HTTPResponse.Status {
        let core = LibraryServerCore(
            config: .init(port: 0, token: "u", editToken: nil, grantRepository: repo),
            dataSource: StaticLibraryDataSource(libraries: []))
        let responder = core.buildRouter().buildResponder()
        let body = HookedBody(buffer: ByteBuffer(string: json), onFirstRead: onFirstRead)
        let request = Request(
            head: HTTPRequest(method: .patch, scheme: "http", authority: "localhost",
                              path: "/api/v1/grants/\(id)",
                              headerFields: [.authorization: "Bearer \(token)",
                                             .contentType: "application/json"]),
            body: RequestBody(asyncSequence: body))
        let context = LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(),
                                                          logger: Logger(label: "grant-update-test")))
        do {
            return try await responder.respond(to: request, context: context).status
        } catch let error as any HTTPResponseError {
            return error.status
        }
    }

    // MARK: - 本文を読んでいる間に消えた grant

    @Test(arguments: RepoKind.allCases)
    private func patchDoesNotRecreateGrantDeletedWhileReadingBody(_ kind: RepoKind) async throws {
        let (repo, cleanup) = Self.makeRepo(kind, initial: [Self.admin(), Self.target()])
        defer { cleanup() }
        let status = try await Self.patch(repo, id: "tgt", token: "ADM", json: #"{"label":"after"}"#,
                                          onFirstRead: { repo.delete(id: "tgt") })
        #expect(status == .notFound)
        #expect(repo.all().contains { $0.id == "tgt" } == false)
    }

    @Test(arguments: RepoKind.allCases)
    private func patchUpdatesExistingGrant(_ kind: RepoKind) async throws {
        let (repo, cleanup) = Self.makeRepo(kind, initial: [Self.admin(), Self.target()])
        defer { cleanup() }
        let status = try await Self.patch(repo, id: "tgt", token: "ADM",
                                          json: #"{"label":"after","tier":"edit"}"#)
        #expect(status == .ok)
        let stored = repo.all().first { $0.id == "tgt" }
        #expect(stored?.label == "after")
        #expect(stored?.tier == .edit)
        #expect(stored?.token == "TGT")
        #expect(repo.all().count == 2)
    }

    // MARK: - 回帰: 呼び手の scope の外の grant・scope を広げる PATCH は今どおり断り、書かない

    @Test(arguments: RepoKind.allCases)
    private func patchOutsideCallerScopeIsStillRefused(_ kind: RepoKind) async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        let scopedAdmin = Grant(id: "admA", label: "adminA", token: "ADMA", tier: .admin,
                                scope: .libraries([a]), createdAt: Self.epoch)
        let other = Grant(id: "gB", label: "b", token: "TOKB", tier: .read,
                          scope: .libraries([b]), createdAt: Self.epoch)
        let (repo, cleanup) = Self.makeRepo(kind, initial: [scopedAdmin, other])
        defer { cleanup() }
        // scope の外の grant は 404。
        #expect(try await Self.patch(repo, id: "gB", token: "ADMA", json: #"{"label":"x"}"#) == .notFound)
        // 自分の grant を別のライブラリへ広げるのは 403。
        let widen = #"{"scope":{"libraries":["\#(b)"]}}"#
        #expect(try await Self.patch(repo, id: "admA", token: "ADMA", json: widen) == .forbidden)
        #expect(try await Self.patch(repo, id: "admA", token: "ADMA", json: #"{"scope":{"all":{}}}"#) == .forbidden)
        let stored = repo.all()
        let storedOther = stored.first { $0.id == "gB" }
        let storedAdmin = stored.first { $0.id == "admA" }
        #expect(storedOther == other)
        #expect(storedAdmin == scopedAdmin)
    }

    // MARK: - repository の update

    private struct Refused: Error {}

    @Test(arguments: RepoKind.allCases)
    private func updateReturnsNilForMissingGrant(_ kind: RepoKind) throws {
        let (repo, cleanup) = Self.makeRepo(kind, initial: [Self.admin()])
        defer { cleanup() }
        var called = false
        let result = repo.update(id: "missing") { _ in called = true }
        #expect(result == nil)
        #expect(called == false)
        #expect(repo.all() == [Self.admin()])
    }

    @Test(arguments: RepoKind.allCases)
    private func updateWritesAndReturnsChangedGrant(_ kind: RepoKind) throws {
        let (repo, cleanup) = Self.makeRepo(kind, initial: [Self.admin(), Self.target()])
        defer { cleanup() }
        let result = repo.update(id: "tgt") { $0.label = "after" }
        #expect(result?.label == "after")
        #expect(repo.all().first { $0.id == "tgt" }?.label == "after")
        #expect(repo.all().count == 2)
    }

    @Test(arguments: RepoKind.allCases)
    private func errorThrownInsideUpdateWritesNothing(_ kind: RepoKind) throws {
        let (repo, cleanup) = Self.makeRepo(kind, initial: [Self.admin(), Self.target()])
        defer { cleanup() }
        #expect(throws: Refused.self) {
            try repo.update(id: "tgt") { g in
                g.label = "changed"
                throw Refused()
            }
        }
        #expect(repo.all().first { $0.id == "tgt" } == Self.target())
    }
}

/// `GrantStore` の書き込みは 1 つの錠で直列にする。並べて走らせても書き込みが失われない。
@Suite("GrantStore serializes writes")
struct GrantStoreSerializationTests {

    @Test func concurrentAddsAreAllKept() async throws {
        let scratch = ScratchDefaults(); defer { scratch.cleanup() }
        let defaults = scratch.defaults
        let box = UncheckedDefaults(defaults)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    GrantStore.add(Grant(id: "g\(i)", label: "g\(i)", token: "T\(i)", tier: .read,
                                         scope: .all, createdAt: Date(timeIntervalSince1970: 0)),
                                   defaults: box.defaults)
                }
            }
        }
        #expect(Set(GrantStore.list(defaults: defaults).map(\.id)).count == 50)
    }

    @Test func upsertAddsThenReplaces() throws {
        let scratch = ScratchDefaults(); defer { scratch.cleanup() }
        let d = scratch.defaults
        let g = Grant(id: "env", label: "a", token: "T1", tier: .admin, scope: .all,
                      createdAt: Date(timeIntervalSince1970: 0))
        GrantStore.upsert(g, defaults: d)
        var g2 = g; g2.token = "T2"
        GrantStore.upsert(g2, defaults: d)
        #expect(GrantStore.list(defaults: d) == [g2])
    }
}

private struct UncheckedDefaults: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ d: UserDefaults) { defaults = d }
}
