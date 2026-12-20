// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// 施錠の変更（POST /lock の現パスワード）と解除（DELETE /lock）の照合も、解錠と同じ試行の枠で数える。
/// 閾値・同時の上限は `UnlockRateLimiter` の今の値を読む（試験に数を書き写さない）。
@Suite("Lock change and removal attempt limit")
struct LockChangeAttemptLimitTests {
    private static let password = "pw123"

    private struct Harness {
        let fixture: TestLibraryFixture
        let core: LibraryServerCore
        let uuid: String
        let maxFailures: Int
        let maxConcurrent: Int
    }

    private func makeHarness(name: String, locked: Bool = true) async throws -> Harness {
        let fixture = try TestLibraryFixture(name: name, bookCount: 0, locked: locked,
                                             password: locked ? Self.password : "")
        let lib = fixture.servedLibrary()
        let core = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: true),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        )
        return Harness(fixture: fixture, core: core, uuid: lib.uuid,
                       maxFailures: await core.unlockRateLimiter.maxFailures,
                       maxConcurrent: await core.unlockRateLimiter.maxConcurrentAttempts)
    }

    private struct UnlockReply: Decodable { let libraryToken: String }

    private static func json(_ value: some Encodable) throws -> ByteBuffer {
        ByteBuffer(bytes: try JSONEncoder().encode(value))
    }

    /// 解錠して書庫の鍵を返す（施錠した書庫の `resolveLibrary` に要る）。
    private func unlock(_ client: some TestClientProtocol, _ uuid: String,
                        password: String = password) async throws -> String {
        var token = ""
        try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
            headers: [.authorization: "Bearer W", .contentType: "application/json"],
            body: .init(string: #"{"password":"\#(password)"}"#)
        ) { response in
            #expect(response.status == .ok)
            token = try JSONDecoder().decode(UnlockReply.self, from: Data(buffer: response.body)).libraryToken
        }
        return token
    }

    /// 解錠を試し、状態コードを返す。
    @discardableResult
    private func tryUnlock(_ client: some TestClientProtocol, _ uuid: String,
                           password: String) async throws -> HTTPResponse.Status {
        try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
            headers: [.authorization: "Bearer W", .contentType: "application/json"],
            body: .init(string: #"{"password":"\#(password)"}"#)
        ) { $0.status }
    }

    private struct Outcome { let status: HTTPResponse.Status; let retryAfter: String? }

    private func deleteLock(_ client: some TestClientProtocol, _ uuid: String, token: String?,
                            body: ByteBuffer?) async throws -> Outcome {
        var headers: HTTPFields = [.authorization: "Bearer W", .contentType: "application/json"]
        if let token { headers[.init("X-Library-Token")!] = token }
        return try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/lock", method: .delete,
            headers: headers, body: body
        ) { Outcome(status: $0.status, retryAfter: $0.headers[.retryAfter]) }
    }

    private func postLock(_ client: some TestClientProtocol, _ uuid: String, token: String?,
                          body: ByteBuffer) async throws -> Outcome {
        var headers: HTTPFields = [.authorization: "Bearer W", .contentType: "application/json"]
        if let token { headers[.init("X-Library-Token")!] = token }
        return try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/lock", method: .post,
            headers: headers, body: body
        ) { Outcome(status: $0.status, retryAfter: $0.headers[.retryAfter]) }
    }

    private func wrongRemove() throws -> ByteBuffer { try Self.json(LockRemoveRequest(currentPassword: "nope")) }
    private func rightRemove() throws -> ByteBuffer { try Self.json(LockRemoveRequest(currentPassword: Self.password)) }
    private func wrongChange() throws -> ByteBuffer {
        try Self.json(LockRequest(password: "next", currentPassword: "nope"))
    }
    /// 同じパスワードへ変える（照合が成功し、書き込みも通る）。
    private func rightChange() throws -> ByteBuffer {
        try Self.json(LockRequest(password: Self.password, currentPassword: Self.password))
    }

    @Test func wrongCurrentPasswordOnDeleteIsLimited() async throws {
        let h = try await makeHarness(name: "LimitDel")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            let token = try await unlock(client, h.uuid)
            for _ in 0..<h.maxFailures {
                #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
            }
            let limited = try await deleteLock(client, h.uuid, token: token, body: rightRemove())
            #expect(limited.status == .tooManyRequests)
            #expect(limited.retryAfter != nil)
        }
        #expect(try h.fixture.db.getLibrarySetting(key: "lock_password_hash") != nil)
    }

    @Test func wrongCurrentPasswordOnChangeIsLimited() async throws {
        let h = try await makeHarness(name: "LimitChange")
        defer { h.fixture.cleanup() }
        let storedHash = try #require(try h.fixture.db.getLibrarySetting(key: "lock_password_hash"))
        try await h.core.buildApplication().test(.router) { client in
            let token = try await unlock(client, h.uuid)
            for _ in 0..<h.maxFailures {
                #expect(try await postLock(client, h.uuid, token: token, body: wrongChange()).status == .forbidden)
            }
            // 正しい現パスワードで別のパスワードへ変えようとしても、枠を使い切った後は断る。
            let toNew = try Self.json(LockRequest(password: "next", currentPassword: Self.password))
            let limited = try await postLock(client, h.uuid, token: token, body: toNew)
            #expect(limited.status == .tooManyRequests)
            #expect(limited.retryAfter != nil)
        }
        // パスワードは変わっていない。
        #expect(try h.fixture.db.getLibrarySetting(key: "lock_password_hash") == storedHash)
    }

    @Test func unlockFailuresCountTowardRemoval() async throws {
        let h = try await makeHarness(name: "LimitShareA")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            let token = try await unlock(client, h.uuid)
            for _ in 0..<h.maxFailures {
                #expect(try await tryUnlock(client, h.uuid, password: "nope") == .forbidden)
            }
            let limited = try await deleteLock(client, h.uuid, token: token, body: rightRemove())
            #expect(limited.status == .tooManyRequests)
            #expect(limited.retryAfter != nil)
        }
    }

    @Test func removalAndChangeFailuresCountTowardUnlock() async throws {
        let h = try await makeHarness(name: "LimitShareB")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            let token = try await unlock(client, h.uuid)
            for i in 0..<h.maxFailures {
                let body = i.isMultiple(of: 2) ? try wrongRemove() : try wrongChange()
                let status = i.isMultiple(of: 2)
                    ? try await deleteLock(client, h.uuid, token: token, body: body).status
                    : try await postLock(client, h.uuid, token: token, body: body).status
                #expect(status == .forbidden)
            }
            #expect(try await tryUnlock(client, h.uuid, password: Self.password) == .tooManyRequests)
        }
    }

    @Test func unreadableRemovalBodyIsNotCounted() async throws {
        let h = try await makeHarness(name: "LimitBadBody")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            let token = try await unlock(client, h.uuid)
            for _ in 0..<(h.maxFailures - 1) {
                #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
            }
            for _ in 0..<(h.maxFailures + 1) {
                let bad = try await deleteLock(client, h.uuid, token: token,
                                               body: ByteBuffer(string: #"{"currentPassword":"#))
                #expect(bad.status == .badRequest)
            }
            // 読めない本文は数えていないので、まだ 1 回は照合できる。
            #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
            #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .tooManyRequests)
        }
    }

    @Test func missingCurrentPasswordIsNotCounted() async throws {
        let h = try await makeHarness(name: "LimitNoCurrent")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            let token = try await unlock(client, h.uuid)
            for _ in 0..<(h.maxFailures - 1) {
                #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
            }
            for _ in 0..<(h.maxFailures + 1) {
                #expect(try await deleteLock(client, h.uuid, token: token, body: nil).status == .forbidden)
                #expect(try await deleteLock(client, h.uuid, token: token,
                                             body: Self.json(LockRemoveRequest(currentPassword: ""))).status == .forbidden)
                #expect(try await postLock(client, h.uuid, token: token,
                                           body: Self.json(LockRequest(password: "next"))).status == .forbidden)
            }
            #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
            #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .tooManyRequests)
        }
    }

    @Test func newLockIsAllowedWhileLockedOut() async throws {
        let h = try await makeHarness(name: "LimitNewLock")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            for _ in 0..<h.maxFailures {
                #expect(try await tryUnlock(client, h.uuid, password: "nope") == .forbidden)
            }
            #expect(try await tryUnlock(client, h.uuid, password: Self.password) == .tooManyRequests)
            // 施錠を外す（同じ主体の締め出しは残したまま）。
            try h.fixture.db.deleteLibrarySetting(key: "lock_password_hash")
            try h.fixture.db.deleteLibrarySetting(key: "lock_password_salt")
            let created = try await postLock(client, h.uuid, token: nil, body: Self.json(LockRequest(password: "fresh")))
            #expect(created.status == .noContent)
        }
        #expect(try h.fixture.db.getLibrarySetting(key: "lock_password_hash") != nil)
    }

    @Test func successfulChangeClearsFailureCount() async throws {
        let h = try await makeHarness(name: "LimitReset")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            var token = try await unlock(client, h.uuid)
            for _ in 0..<(h.maxFailures - 1) {
                #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
            }
            #expect(try await postLock(client, h.uuid, token: token, body: rightChange()).status == .noContent)
            // 変えた後は書庫の鍵を取り直す（鍵は照合した世代に結び付く）。
            token = try await unlock(client, h.uuid)
            for _ in 0..<(h.maxFailures - 1) {
                #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
            }
            #expect(try await deleteLock(client, h.uuid, token: token, body: rightRemove()).status == .noContent)
        }
        #expect(try h.fixture.db.getLibrarySetting(key: "lock_password_hash") == nil)
    }

    /// 照合の失敗・成功・本文の誤り・現パスワードなし・書き込みの衝突の後に、枠が残らない。
    /// 残ると同時の上限に達し、続く要求が 429 になる。
    @Test func attemptSlotsAreReturnedOnEveryPath() async throws {
        let h = try await makeHarness(name: "LimitSlots")
        defer { h.fixture.cleanup() }
        try await h.core.buildApplication().test(.router) { client in
            for _ in 0...(h.maxConcurrent + 1) {
                let token = try await unlock(client, h.uuid)
                #expect(try await deleteLock(client, h.uuid, token: token, body: wrongRemove()).status == .forbidden)
                #expect(try await postLock(client, h.uuid, token: token, body: wrongChange()).status == .forbidden)
                #expect(try await deleteLock(client, h.uuid, token: token,
                                             body: ByteBuffer(string: "{")).status == .badRequest)
                #expect(try await deleteLock(client, h.uuid, token: token, body: nil).status == .forbidden)
                #expect(try await postLock(client, h.uuid, token: token, body: rightChange()).status == .noContent)
                let fresh = try await unlock(client, h.uuid)
                // 同じ現パスワードで 2 つの変更を同時に送る。片方が書き、もう片方は衝突（409）か、
                // 先に変わった世代で書庫の鍵が古くなった 403 になる。どちらでも枠は返る。
                let body = try rightChange()
                async let first = postLock(client, h.uuid, token: fresh, body: body)
                async let second = postLock(client, h.uuid, token: fresh, body: body)
                let statuses = [try await first.status, try await second.status]
                #expect(statuses.contains(.noContent))
                #expect(!statuses.contains(.tooManyRequests))
            }
            // 同時の上限まで続けて照合へ入れる（どの道でも枠が残っていない）。
            for _ in 0..<h.maxConcurrent {
                #expect(try await tryUnlock(client, h.uuid, password: Self.password) == .ok)
            }
        }
    }
}
