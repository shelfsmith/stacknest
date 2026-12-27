// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Synchronization
import LibraryServerAPI
import AppCore
@testable import LibraryServer

@Suite("Unlock flow")
struct UnlockTests {
    private func makeLockedFixtureApp() throws -> (TestLibraryFixture, some ApplicationProtocol, String) {
        let fixture = try TestLibraryFixture(name: "Locked", bookCount: 2, locked: true, password: "pw123")
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        return (fixture, app, lib.uuid)
    }

    @Test func unlockWithCorrectPasswordIssuesToken() async throws {
        let (fixture, app, uuid) = try makeLockedFixtureApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                body: .init(string: #"{"password":"pw123"}"#)
            ) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body).contains("\"libraryToken\""))
            }
        }
    }

    @Test func unlockWithWrongPasswordIs403() async throws {
        let (fixture, app, uuid) = try makeLockedFixtureApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                body: .init(string: #"{"password":"nope"}"#)
            ) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    /// ロック庫のリソースはライブラリトークン無しでは 403、unlock 後のトークン付きで 200。
    @Test func lockedLibraryResourcesRequireLibraryToken() async throws {
        let (fixture, app, uuid) = try makeLockedFixtureApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .forbidden)
            }
            var libraryToken = ""
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                body: .init(string: #"{"password":"pw123"}"#)
            ) { response in
                struct R: Decodable { let libraryToken: String }
                libraryToken = try JSONDecoder().decode(R.self, from: Data(buffer: response.body)).libraryToken
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books", method: .get,
                headers: [.authorization: "Bearer tk",
                          .init("X-Library-Token")!: libraryToken]
            ) { response in
                #expect(response.status == .ok)
            }
        }
    }

    /// ライブラリトークンは TTL（テストでは短縮注入）で失効する。
    @Test func libraryTokenExpiresAfterTTL() async throws {
        let now = ManualNow()
        let store = LibraryTokenStore(ttl: .milliseconds(50), now: { now() })
        let t = await store.issueToken(for: "lib1", credential: "H1", principal: "legacy")
        #expect(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "legacy"))
        now.advance(by: .milliseconds(49))
        #expect(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "legacy"))
        now.advance(by: .milliseconds(2))
        #expect(!(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "legacy")))
    }

    /// 時計を差し込めるようにした後も、既定（引数なし）の時計は実時間で進み、トークンは失効する。
    @Test func defaultClockStillExpires() async throws {
        let store = LibraryTokenStore(ttl: .milliseconds(1))
        let t = await store.issueToken(for: "lib1", credential: "H1", principal: "legacy")
        try await waitUntil("library token expires on the default clock") {
            !(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "legacy"))
        }
    }

    /// G25d: ★パスワードが変更されたら、発行済みトークンは即座に失効する。
    /// これが無いと「認証した世代とは別のパスワードになった庫」に 24 時間アクセスできてしまう。
    @Test func libraryTokenIsInvalidatedWhenPasswordChanges() async throws {
        let store = LibraryTokenStore()
        let t = await store.issueToken(for: "lib1", credential: "H1", principal: "legacy")
        #expect(await store.isValid(t, for: "lib1", currentCredential: "H1", principal: "legacy"))
        // 管理者が別パスワードへ変更 → 現行世代が H2 になる。
        #expect(!(await store.isValid(t, for: "lib1", currentCredential: "H2", principal: "legacy")))
    }

    /// G25d: 施錠が解除されたら（現行世代が無い）トークンは無効。
    @Test func libraryTokenIsInvalidWhenLockRemoved() async throws {
        let store = LibraryTokenStore()
        let t = await store.issueToken(for: "lib1", credential: "H1", principal: "legacy")
        #expect(!(await store.isValid(t, for: "lib1", currentCredential: nil, principal: "legacy")))
    }

    /// G25d: 別ライブラリのトークンは、たまたま同じ世代文字列でも通らない。
    @Test func libraryTokenIsScopedToItsLibrary() async throws {
        let store = LibraryTokenStore()
        let t = await store.issueToken(for: "lib1", credential: "H1", principal: "legacy")
        #expect(!(await store.isValid(t, for: "lib2", currentCredential: "H1", principal: "legacy")))
    }

    /// #2a: グラントの scope 外のライブラリに対する unlock は 404（既存/未存在の判別を与えない）。
    /// A に scope された grant で B の unlock を叩く → 404。同じ grant で A を正しいパスワードで
    /// unlock すると 200（scope 内は既存どおり動作する = regression なし）。
    @Test func unlockOutOfScopeLibraryIs404() async throws {
        let fa = try TestLibraryFixture(name: "UA", bookCount: 1, locked: true, password: "pwA")
        defer { fa.cleanup() }
        let fb = try TestLibraryFixture(name: "UB", bookCount: 1, locked: true, password: "pwB")
        defer { fb.cleanup() }
        let a = fa.servedLibrary(); let b = fb.servedLibrary()
        let g = Grant(id: "g", label: "scopedA", token: "SCA", tier: .edit,
                      scope: .libraries([a.uuid]), createdAt: Date(timeIntervalSince1970: 0))
        let app = LibraryServerCore(
            config: .init(port: 0, token: "unused", editToken: nil, grantsProvider: { [g] }),
            dataSource: StaticLibraryDataSource(libraries: [a, b])
        ).buildApplication()
        try await app.test(.router) { client in
            // scope 外（B）: パスワード違いでも 404（存在の有無を漏らさない）
            try await client.execute(
                uri: "/api/v1/libraries/\(b.uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer SCA", .contentType: "application/json"],
                body: .init(string: #"{"password":"pwB"}"#)
            ) { response in
                #expect(response.status == .notFound)
            }
            // scope 内（A）: 正しいパスワードなら従来どおり 200
            try await client.execute(
                uri: "/api/v1/libraries/\(a.uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer SCA", .contentType: "application/json"],
                body: .init(string: #"{"password":"pwA"}"#)
            ) { response in
                #expect(response.status == .ok)
            }
        }
    }

    /// 1 回の試行（枠の確保 → 検証 → 後始末）をまとめたヘルパ。
    /// G23 Codex High #2 で API が begin/finish の 2 段構えになったため、テストからもこの形で呼ぶ。
    private func attempt(_ rl: UnlockRateLimiter, _ uuid: String, _ principal: String,
                         success: Bool, now: Date) async -> UnlockRateLimiter.AttemptPermit {
        let permit = await rl.beginAttempt(uuid, principal: principal, now: now)
        if permit == .granted {
            await rl.finishAttempt(uuid, principal: principal, success: success, now: now)
        }
        return permit
    }

    /// #2: UnlockRateLimiter は閾値到達でロックアウトし、期限切れ／成功でリセットする。
    /// G23 (M3): キーが library 単体から library＋principal に変わったため principal を明示する。
    @Test func rateLimiterLocksOutAfterThresholdAndResets() async {
        let rl = UnlockRateLimiter(maxFailures: 2, lockoutSeconds: 30)
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(await attempt(rl, "L", "p", success: false, now: t0) == .granted)   // 1 回目 < 閾値
        #expect(await attempt(rl, "L", "p", success: false, now: t0) == .granted)   // 2 回目で閾値到達
        #expect(await attempt(rl, "L", "p", success: false, now: t0) == .lockedOut(retryAfter: 30))
        // 期限切れで解除される。
        let later = t0.addingTimeInterval(31)
        #expect(await attempt(rl, "L", "p", success: true, now: later) == .granted)
        // 成功でリセットされたので、また閾値まで試せる。
        #expect(await attempt(rl, "L", "p", success: false, now: later) == .granted)
    }

    // MARK: - G23 (M3): principal 単位のロックアウト

    /// M3 の要: ある共有相手の連続失敗が、正当な所有者や他の相手を締め出してはならない。
    @Test func lockoutIsScopedToPrincipal() async {
        let rl = UnlockRateLimiter(maxFailures: 3, lockoutSeconds: 30)
        let t0 = Date(timeIntervalSince1970: 1000)
        for _ in 0..<3 { _ = await attempt(rl, "L", "attacker", success: false, now: t0) }
        #expect(await rl.beginAttempt("L", principal: "attacker", now: t0) == .lockedOut(retryAfter: 30))
        #expect(await rl.beginAttempt("L", principal: "owner", now: t0) == .granted)
    }

    /// 同じ principal でも別ライブラリなら独立して数える。
    @Test func lockoutIsScopedToLibrary() async {
        let rl = UnlockRateLimiter(maxFailures: 2, lockoutSeconds: 30)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = await attempt(rl, "L1", "p", success: false, now: t0)
        _ = await attempt(rl, "L1", "p", success: false, now: t0)
        #expect(await rl.beginAttempt("L1", principal: "p", now: t0) == .lockedOut(retryAfter: 30))
        #expect(await rl.beginAttempt("L2", principal: "p", now: t0) == .granted)
    }

    /// 429 に載せる Retry-After の値（残り秒・切り上げ・最低 1）。
    @Test func retryAfterReportsRemainingSeconds() async {
        let rl = UnlockRateLimiter(maxFailures: 1, lockoutSeconds: 30)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = await attempt(rl, "L", "p", success: false, now: t0)   // 1 回で閾値到達
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .lockedOut(retryAfter: 30))
        #expect(await rl.beginAttempt("L", principal: "p", now: t0.addingTimeInterval(29.5))
                == .lockedOut(retryAfter: 1))
        #expect(await rl.beginAttempt("L", principal: "p", now: t0.addingTimeInterval(31)) == .granted)
        #expect(await rl.beginAttempt("L", principal: "other", now: t0) == .granted)
    }

    /// 成功はその principal のカウンタだけを消す。
    @Test func successClearsOnlyThatPrincipal() async {
        let rl = UnlockRateLimiter(maxFailures: 2, lockoutSeconds: 30)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = await attempt(rl, "L", "a", success: false, now: t0)
        _ = await attempt(rl, "L", "b", success: false, now: t0)
        _ = await attempt(rl, "L", "a", success: true, now: t0)    // a は成功でリセット
        _ = await attempt(rl, "L", "b", success: false, now: t0)   // b は 2 回目 → 閾値到達
        #expect(await rl.beginAttempt("L", principal: "b", now: t0) == .lockedOut(retryAfter: 30))
        #expect(await rl.beginAttempt("L", principal: "a", now: t0) == .granted)
    }

    // MARK: - G23 Codex High #2: 並行試行によるレート制限の迂回

    /// **本命の回帰**: 失敗を記録する前に同時要求を投げても、閾値を超えて検証へ入れない。
    /// 修正前は判定と記録の間に PBKDF2 検証が挟まっており、同時要求がすべてゲートを通過できた。
    @Test func concurrentAttemptsCannotBypassThreshold() async {
        let rl = UnlockRateLimiter(maxFailures: 3, lockoutSeconds: 30, maxConcurrentAttempts: 10)
        let t0 = Date(timeIntervalSince1970: 1000)
        // 誰も finish しないまま（＝全員が検証中）10 本を同時に投げる。
        var granted = 0
        for _ in 0..<10 {
            if await rl.beginAttempt("L", principal: "p", now: t0) == .granted { granted += 1 }
        }
        // 検証へ入れたのは閾値の 3 本まで。残りは弾かれる。
        #expect(granted == 3)
    }

    /// 同時実行数の上限そのものも効く（PBKDF2 の CPU 消費を抑えるガード）。
    @Test func concurrentAttemptsAreCappedIndependently() async {
        let rl = UnlockRateLimiter(maxFailures: 100, lockoutSeconds: 30, maxConcurrentAttempts: 2)
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .granted)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .granted)
        // 閾値には余裕があるが、検証中が 2 本なので次は待たされる。
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .tooManyConcurrent(retryAfter: 1))
        // 1 本終われば枠が空く。
        await rl.finishAttempt("L", principal: "p", success: false, now: t0)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .granted)
    }

    /// 並行上限は principal ごとに独立している（他人の同時試行が所有者を妨げない）。
    @Test func concurrencyCapIsScopedToPrincipal() async {
        let rl = UnlockRateLimiter(maxFailures: 100, lockoutSeconds: 30, maxConcurrentAttempts: 1)
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(await rl.beginAttempt("L", principal: "attacker", now: t0) == .granted)
        #expect(await rl.beginAttempt("L", principal: "attacker", now: t0) == .tooManyConcurrent(retryAfter: 1))
        #expect(await rl.beginAttempt("L", principal: "owner", now: t0) == .granted)
    }

    /// #2: 連続失敗が閾値（既定 5）を超えると unlock が 429 で拒否される（正しいパスワードでも拒否）。
    @Test func repeatedWrongPasswordEventuallyRateLimited() async throws {
        let (fixture, app, uuid) = try makeLockedFixtureApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            for _ in 0..<5 {   // 既定 maxFailures=5：5 回まで 403
                try await client.execute(
                    uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                    headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                    body: .init(string: #"{"password":"nope"}"#)
                ) { #expect($0.status == .forbidden) }
            }
            // 6 回目はロックアウト → 429
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                body: .init(string: #"{"password":"nope"}"#)
            ) { #expect($0.status == .tooManyRequests) }
            // ロックアウト中は正しいパスワードでも 429（ブルートフォース抑止）
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                body: .init(string: #"{"password":"pw123"}"#)
            ) { #expect($0.status == .tooManyRequests) }
        }
    }

    /// 本文の誤り（JSON として読めない）は失敗に数えず、それまでの失敗の数も消さない。
    @Test func malformedBodyKeepsFailureCount() async throws {
        let (fixture, app, uuid) = try makeLockedFixtureApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            func send(_ body: String, _ expected: HTTPResponse.Status) async throws {
                try await client.execute(
                    uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                    headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                    body: .init(string: body)
                ) { #expect($0.status == expected) }
            }
            for _ in 0..<4 { try await send(#"{"password":"nope"}"#, .forbidden) }
            try await send(#"{"password":"#, .badRequest)
            try await send(#"{"password":"nope"}"#, .forbidden)
            try await send(#"{"password":"nope"}"#, .tooManyRequests)
        }
    }

    /// 1 回の締め出しを起こす（閾値まで失敗させ、締め出しの長さを返す）。
    private func lockOut(_ rl: UnlockRateLimiter, _ uuid: String, _ principal: String,
                         at now: Date) async -> Int? {
        for _ in 0..<5 {   // 既定の閾値
            #expect(await attempt(rl, uuid, principal, success: false, now: now) == .granted)
        }
        if case .lockedOut(let s) = await rl.beginAttempt(uuid, principal: principal, now: now) { return s }
        return nil
    }

    /// 締め出しが続けて起きるたびに長さが倍になり、上限で止まる。
    @Test func repeatedLockoutsDoubleUpToCap() async {
        let rl = UnlockRateLimiter()
        var t = Date(timeIntervalSince1970: 1000)
        for expected in [30, 60, 120, 240, 300, 300] {
            let length = await lockOut(rl, "L", "p", at: t)
            #expect(length == expected)
            t = t.addingTimeInterval(TimeInterval(expected))   // 切れた直後
        }
    }

    /// 成功で延びが消え、次の締め出しは 30 秒に戻る。
    @Test func successResetsLockoutLength() async {
        let rl = UnlockRateLimiter()
        var t = Date(timeIntervalSince1970: 1000)
        #expect(await lockOut(rl, "L", "p", at: t) == 30)
        t = t.addingTimeInterval(30)
        #expect(await lockOut(rl, "L", "p", at: t) == 60)
        t = t.addingTimeInterval(60)
        #expect(await attempt(rl, "L", "p", success: true, now: t) == .granted)
        #expect(await lockOut(rl, "L", "p", at: t) == 30)
    }

    /// 失敗の無い 3600 秒で延びが消える（少し手前では残る）。
    @Test func lockoutLengthResetsAfterQuietHour() async {
        let rl = UnlockRateLimiter()
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(await lockOut(rl, "L", "p", at: t0) == 30)
        #expect(await lockOut(rl, "L", "p", at: t0.addingTimeInterval(3599)) == 60)

        let rl2 = UnlockRateLimiter()
        #expect(await lockOut(rl2, "L", "p", at: t0) == 30)
        #expect(await lockOut(rl2, "L", "p", at: t0.addingTimeInterval(3600)) == 30)
    }

    /// 延びた締め出しはその主体・その書庫だけに掛かる。
    @Test func extendedLockoutIsScopedToPrincipalAndLibrary() async {
        let rl = UnlockRateLimiter()
        var t = Date(timeIntervalSince1970: 1000)
        #expect(await lockOut(rl, "L", "p", at: t) == 30)
        t = t.addingTimeInterval(30)
        #expect(await lockOut(rl, "L", "p", at: t) == 60)
        #expect(await rl.beginAttempt("L", principal: "other", now: t) == .granted)
        #expect(await rl.beginAttempt("L2", principal: "p", now: t) == .granted)
        await rl.finishAttempt("L", principal: "other", success: true, now: t)
        await rl.finishAttempt("L2", principal: "p", success: true, now: t)
        // ほかの主体・ほかの書庫の最初の締め出しは 30 秒のまま。
        #expect(await lockOut(rl, "L", "other", at: t) == 30)
        #expect(await lockOut(rl, "L2", "p", at: t) == 30)
    }

    /// 検証中の試行で閾値に届いても締め出しはまだ始まらず、記録された失敗で 1 回だけ始まる。
    @Test func lockoutStartsFromRecordedFailuresWhileAttemptsInFlight() async {
        let rl = UnlockRateLimiter()
        let t0 = Date(timeIntervalSince1970: 1000)
        for _ in 0..<3 { _ = await attempt(rl, "L", "p", success: false, now: t0) }
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .granted)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .granted)
        // 数 3 ＋検証中 2 で閾値に届く。次は待たせるだけで、締め出しは始めない。
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .tooManyConcurrent(retryAfter: 1))
        await rl.finishAttempt("L", principal: "p", success: false, now: t0)
        await rl.finishAttempt("L", principal: "p", success: false, now: t0)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0.addingTimeInterval(1))
                == .lockedOut(retryAfter: 29))
        #expect(await lockOut(rl, "L", "p", at: t0.addingTimeInterval(30)) == 60)
    }

    /// 閾値の手前で検証中の試行があるときは、次の試行を待たせるだけで締め出しを始めない。
    /// 検証中の試行が枠を返せば締め出しは無く、次の締め出しの長さも最初の長さのまま。
    @Test func inFlightAttemptAtThresholdDoesNotStartLockout() async {
        let rl = UnlockRateLimiter()
        let t0 = Date(timeIntervalSince1970: 1000)
        for _ in 0..<4 { _ = await attempt(rl, "L", "p", success: false, now: t0) }
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .granted)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .tooManyConcurrent(retryAfter: 1))
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .tooManyConcurrent(retryAfter: 1))
        await rl.releaseAttempt("L", principal: "p", now: t0)
        // 締め出しは始まっていない。数は 4 のままなので、あと 1 回の失敗で最初の長さの締め出しになる。
        #expect(await attempt(rl, "L", "p", success: false, now: t0) == .granted)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .lockedOut(retryAfter: 30))
    }

    /// 締め出しが 1 回あった後でも、検証中の試行で閾値に届くだけでは次の段へ進まない。
    @Test func inFlightAttemptAtThresholdDoesNotExtendLockout() async {
        let rl = UnlockRateLimiter()
        var t = Date(timeIntervalSince1970: 1000)
        #expect(await lockOut(rl, "L", "p", at: t) == 30)
        t = t.addingTimeInterval(30)
        for _ in 0..<4 { _ = await attempt(rl, "L", "p", success: false, now: t) }
        #expect(await rl.beginAttempt("L", principal: "p", now: t) == .granted)
        for _ in 0..<3 {
            #expect(await rl.beginAttempt("L", principal: "p", now: t) == .tooManyConcurrent(retryAfter: 1))
        }
        await rl.releaseAttempt("L", principal: "p", now: t)
        // 2 回目の締め出しは 60 秒（段が 1 つだけ進んだ）。
        #expect(await attempt(rl, "L", "p", success: false, now: t) == .granted)
        #expect(await rl.beginAttempt("L", principal: "p", now: t) == .lockedOut(retryAfter: 60))
    }

    /// 枠だけ返す入口は、失敗の数も締め出しも変えずに同時実行の枠を空ける。
    @Test func releaseAttemptFreesSlotWithoutTouchingCount() async {
        let rl = UnlockRateLimiter(maxFailures: 4, lockoutSeconds: 30, maxConcurrentAttempts: 1)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = await attempt(rl, "L", "p", success: false, now: t0)
        _ = await attempt(rl, "L", "p", success: false, now: t0)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .granted)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .tooManyConcurrent(retryAfter: 1))
        await rl.releaseAttempt("L", principal: "p", now: t0)
        // 枠は空いた。数は 2 のままなので、あと 2 回の失敗で締め出しになる。
        #expect(await attempt(rl, "L", "p", success: false, now: t0) == .granted)
        #expect(await attempt(rl, "L", "p", success: false, now: t0) == .granted)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .lockedOut(retryAfter: 30))
        // 締め出し中に枠を返しても締め出しは解けない。
        await rl.releaseAttempt("L", principal: "p", now: t0)
        #expect(await rl.beginAttempt("L", principal: "p", now: t0) == .lockedOut(retryAfter: 30))
    }

    /// 非ロック庫はライブラリトークン不要。
    @Test func unlockedLibraryNeedsNoLibraryToken() async throws {
        let fixture = try TestLibraryFixture(name: "Open", bookCount: 1)
        defer { fixture.cleanup() }
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(fixture.servedLibrary().uuid)/books", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
            }
        }
    }

    // MARK: - 断った理由のヘッダ（`X-StackNest-Refusal: password`）

    private static let refusal = HTTPField.Name("X-StackNest-Refusal")!
    private static let lockedMark = HTTPField.Name("X-Library-Locked")!

    /// 施錠した書庫（パスワード `pw123`）のサーバ。鍵 `W` は `adminTier` なら管理、違えば編集まで。
    private func makeAdminApp(locked: Bool = true, adminTier: Bool = true, allowedAuthorities: Set<String>? = nil) throws
        -> (TestLibraryFixture, some ApplicationProtocol, String) {
        let fixture = try TestLibraryFixture(name: "Refusal", bookCount: 0, locked: locked,
                                             password: locked ? "pw123" : "")
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: adminTier, allowedAuthorities: allowedAuthorities),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        return (fixture, app, lib.uuid)
    }

    private func send(_ client: some TestClientProtocol, _ method: HTTPRequest.Method, _ path: String,
                      libraryToken: String? = nil, _ body: String) async throws -> TestResponse {
        var headers: HTTPFields = [.authorization: "Bearer W", .contentType: "application/json"]
        if let libraryToken { headers[.init("X-Library-Token")!] = libraryToken }
        return try await client.execute(uri: "/api/v1/libraries/\(path)", method: method, headers: headers,
                                        body: .init(string: body)) { $0 }
    }

    private struct IssuedToken: Decodable { let libraryToken: String }

    private func issueToken(_ client: some TestClientProtocol, _ uuid: String) async throws -> String {
        let r = try await send(client, .post, "\(uuid)/unlock", #"{"password":"pw123"}"#)
        #expect(r.status == .ok)
        #expect(r.headers[Self.refusal] == nil)
        return try JSONDecoder().decode(IssuedToken.self, from: Data(buffer: r.body)).libraryToken
    }

    @Test func wrongPasswordOnUnlockIsMarked() async throws {
        let (fixture, app, uuid) = try makeAdminApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            let r = try await send(client, .post, "\(uuid)/unlock", #"{"password":"nope"}"#)
            #expect(r.status == .forbidden)
            #expect(r.headers[Self.refusal] == "password")
            #expect(r.headers[Self.lockedMark] == nil)
            #expect(r.body.readableBytes == 0)
        }
    }

    /// 現在のパスワードが違うとき・送られていないとき。
    @Test(arguments: [HTTPRequest.Method.post, .delete], [#","currentPassword":"nope""#, #","currentPassword":"""#, ""])
    func wrongOrMissingCurrentPasswordIsMarked(_ method: HTTPRequest.Method, _ current: String) async throws {
        let (fixture, app, uuid) = try makeAdminApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            let token = try await issueToken(client, uuid)
            let r = try await send(client, method, "\(uuid)/lock", libraryToken: token, #"{"password":"next"\#(current)}"#)
            #expect(r.status == .forbidden)
            #expect(r.headers[Self.refusal] == "password")
            #expect(r.headers[Self.lockedMark] == nil)
            #expect(r.body.readableBytes == 0)
        }
    }

    /// 権限の不足（管理でない鍵）と施錠（書庫の鍵なし）の 403 には付かない。
    @Test(arguments: [HTTPRequest.Method.post, .delete], [false, true])
    func otherRefusalsOfALockChangeAreNotMarked(_ method: HTTPRequest.Method, _ adminTier: Bool) async throws {
        let (fixture, app, uuid) = try makeAdminApp(adminTier: adminTier)
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            let r = try await send(client, method, "\(uuid)/lock", #"{"password":"next","currentPassword":"nope"}"#)
            #expect(r.status == .forbidden)
            #expect(r.headers[Self.lockedMark] == (adminTier ? "1" : nil))
            #expect(r.headers[Self.refusal] == nil)
        }
    }

    /// `Host` で断った 403 には付かない（`.router` の Host は `localhost`）。
    @Test func aRefusedHostIsNotMarked() async throws {
        let (fixture, app, uuid) = try makeAdminApp(allowedAuthorities: ["127.0.0.1:51234"])
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            let r = try await send(client, .post, "\(uuid)/unlock", #"{"password":"nope"}"#)
            #expect(r.status == .forbidden)
            #expect(r.headers[Self.refusal] == nil)
        }
    }

    @Test func tooManyAttemptsAreNotMarked() async throws {
        let (fixture, app, uuid) = try makeAdminApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            var last = try await send(client, .post, "\(uuid)/unlock", #"{"password":"nope"}"#)
            for _ in 0..<20 where last.status == .forbidden {
                last = try await send(client, .post, "\(uuid)/unlock", #"{"password":"nope"}"#)
            }
            #expect(last.status == .tooManyRequests)
            #expect(last.headers[Self.refusal] == nil)
        }
    }

    /// 施錠していない書庫には照らすパスワードが無いので、403 でも付かない。
    @Test func unlockingAnOpenLibraryIsNotMarked() async throws {
        let (fixture, app, uuid) = try makeAdminApp(locked: false)
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            let r = try await send(client, .post, "\(uuid)/unlock", #"{"password":"nope"}"#)
            #expect(r.status == .forbidden)
            #expect(r.headers[Self.refusal] == nil)
        }
    }

    /// 本文の無い解除も、今のパスワードが送られていないものとして印を付ける。
    @Test func removingALockWithoutABodyIsMarked() async throws {
        let (fixture, app, uuid) = try makeAdminApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            let token = try await issueToken(client, uuid)
            let r = try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/lock", method: .delete,
                headers: [.authorization: "Bearer W", .init("X-Library-Token")!: token]) { $0 }
            #expect(r.status == .forbidden)
            #expect(r.headers[Self.refusal] == "password")
            #expect(r.headers[Self.lockedMark] == nil)
        }
    }

    /// 施錠の有無を読んだ直後に書庫が閉じたら、照らすパスワードが無いので印を付けない。
    /// `library_settings` の読み取りは、施錠の門・施錠の有無・照合の順。2 つ目の実行中に閉じる。
    @Test(arguments: [HTTPRequest.Method.post, .delete])
    func aLibraryClosedBeforeTheCheckIsNotMarked(_ method: HTTPRequest.Method) async throws {
        let (fixture, app, uuid) = try makeAdminApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            let token = try await issueToken(client, uuid)
            let reads = Mutex(0)
            let db = fixture.db
            try db.write { conn in
                conn.trace { event in
                    guard "\(event)".contains("library_settings") else { return }
                    if reads.withLock({ $0 += 1; return $0 }) == 2 { db.close() }
                }
            }
            let r = try await send(client, method, "\(uuid)/lock", libraryToken: token,
                                   #"{"password":"next","currentPassword":"nope"}"#)
            #expect(reads.withLock { $0 } == 2)
            #expect(r.status == .forbidden)
            #expect(r.headers[Self.refusal] == nil)
            #expect(r.headers[Self.lockedMark] == nil)
        }
    }
}
