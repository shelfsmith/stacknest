// SPDX-License-Identifier: MIT
import Foundation
import Testing
import StackNestTestSupport
@testable import AppCore

@Suite("G60: 本専用の読み取りトークンの保存")
struct ViewerTokenStoreTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 60 * 60

    private func freshDefaults() -> (UserDefaults, String) {
        let temp = TemporaryDefaults("g60-tokens")
        return (temp.defaults, temp.suiteName)
    }

    /// `.valid` の中身を ID で確かめる（Date の往復誤差に左右されないため）。
    private func validRecord(_ lookup: ViewerTokenLookup) -> ViewerTokenRecord? {
        if case .valid(let r) = lookup { return r }
        return nil
    }

    @Test func issuedTokenIsValidForItsBookAndIssuer() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let issued = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer,
                                 lockCredential: nil, now: t0)
        #expect(issued.token.count == 43)
        #expect(issued.record.libraryUUID == "LIB-1")
        #expect(issued.record.bookID == 7)
        #expect(issued.record.issuer == .sharedServer)
        #expect(issued.record.issuedAt == t0)
        #expect(issued.record.expiresAt == t0.addingTimeInterval(30 * day))
        #expect(issued.record.lockFingerprint == nil)
        #expect(validRecord(store.lookup(token: issued.token, issuer: .sharedServer, now: t0))?.id == issued.record.id)
    }

    /// 平文のトークンは print・dump・失敗メッセージに出さない。
    @Test func issuedTokenDescriptionsRedactThePlaintext() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let issued = ViewerTokenStore(defaults: d).issue(
            libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil)
        #expect(!String(describing: issued).contains(issued.token))
        #expect(!String(reflecting: issued).contains(issued.token))
        #expect(!"\(issued)".contains(issued.token))
    }

    @Test func onlyTheHashIsStored() throws {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let issued = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer,
                                 lockCredential: nil, now: t0)
        #expect(issued.record.tokenHash == ViewerTokenStore.hash(issued.token))
        #expect(issued.record.tokenHash != issued.token)
        let raw = try #require(d.data(forKey: ViewerTokenStore.defaultsKey))
        let text = try #require(String(data: raw, encoding: .utf8))
        #expect(!text.contains(issued.token), "平文のトークンを保存してはいけない")
        #expect(text.contains(issued.record.tokenHash))
    }

    @Test func anotherIssuerCannotUseTheToken() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let issued = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .localEndpoint,
                                 lockCredential: nil, now: t0)
        #expect(store.lookup(token: issued.token, issuer: .sharedServer, now: t0) == .unknown)
        #expect(validRecord(store.lookup(token: issued.token, issuer: .localEndpoint, now: t0)) != nil)
    }

    @Test func expiredTokenIsReportedAsExpired() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let issued = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer,
                                 lockCredential: nil, now: t0)
        let justBefore = t0.addingTimeInterval(30 * day - 1)
        #expect(validRecord(store.lookup(token: issued.token, issuer: .sharedServer, now: justBefore)) != nil)
        #expect(store.lookup(token: issued.token, issuer: .sharedServer, now: t0.addingTimeInterval(30 * day)) == .expired)
    }

    @Test func unknownTokenIsUnknown() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        #expect(store.lookup(token: "not-issued", issuer: .sharedServer, now: t0) == .unknown)
    }

    @Test func tokensSurviveARestart() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let issued = ViewerTokenStore(defaults: d)
            .issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil, now: t0)
        let reopened = ViewerTokenStore(defaults: d)
        #expect(validRecord(reopened.lookup(token: issued.token, issuer: .sharedServer, now: t0))?.id == issued.record.id)
    }

    @Test func reopeningIssuesANewTokenAndKeepsTheOld() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let a = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil, now: t0)
        let b = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil, now: t0)
        #expect(a.token != b.token)
        #expect(validRecord(store.lookup(token: a.token, issuer: .sharedServer, now: t0)) != nil)
        #expect(validRecord(store.lookup(token: b.token, issuer: .sharedServer, now: t0)) != nil)
    }

    @Test func pruneDropsOnlyExpiredAndPersists() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let old = store.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .sharedServer, lockCredential: nil, now: t0)
        let fresh = store.issue(libraryUUID: "LIB-1", bookID: 2, issuer: .sharedServer, lockCredential: nil,
                                now: t0.addingTimeInterval(10 * day))
        #expect(store.pruneExpired(now: t0.addingTimeInterval(35 * day)) == 1)
        #expect(store.allRecords().map(\.id) == [fresh.record.id])
        #expect(ViewerTokenStore(defaults: d).allRecords().map(\.id) == [fresh.record.id])
        #expect(store.lookup(token: old.token, issuer: .sharedServer, now: t0) == .unknown)
    }

    @Test func issuingAlsoDropsExpired() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        _ = store.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .sharedServer, lockCredential: nil, now: t0)
        let later = store.issue(libraryUUID: "LIB-1", bookID: 2, issuer: .sharedServer, lockCredential: nil,
                                now: t0.addingTimeInterval(31 * day))
        #expect(store.allRecords().map(\.id) == [later.record.id])
    }

    /// I-3: 共有サーバで発行したトークンは発行元のグラントを覚える。アプリが手元で出したものは nil。
    @Test func recordsTheIssuingGrant() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let byGrant = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer,
                                  lockCredential: nil, issuedByGrantID: "grant-1", now: t0)
        let local = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .localEndpoint,
                                lockCredential: nil, now: t0)
        #expect(byGrant.record.issuedByGrantID == "grant-1")
        #expect(local.record.issuedByGrantID == nil)
        let reopened = ViewerTokenStore(defaults: d).allRecords()
        #expect(reopened.first { $0.id == byGrant.record.id }?.issuedByGrantID == "grant-1")
    }

    @Test func lockFingerprintFollowsTheCredential() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        #expect(ViewerTokenStore.lockFingerprint(for: nil) == nil)
        let a = ViewerTokenStore.lockFingerprint(for: "hash-1")
        #expect(a != nil)
        #expect(a == ViewerTokenStore.lockFingerprint(for: "hash-1"))
        #expect(a != ViewerTokenStore.lockFingerprint(for: "hash-2"))
        #expect(a != "hash-1", "ロックのハッシュそのものを写して保存しない")
        let issued = ViewerTokenStore(defaults: d)
            .issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: "hash-1", now: t0)
        #expect(issued.record.lockFingerprint == a)
    }

    // MARK: - G60 v3: 初めて使われたことの記録

    private final class Wins: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    @Test func firstUseIsWrittenOnce() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let issued = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil, now: t0)
        #expect(store.record(id: issued.record.id)?.firstUsedAt == nil, "発行しただけでは使っていない")
        #expect(store.recordFirstUse(id: issued.record.id, viewer: "com.example.viewer/1.0; format=1",
                                     now: t0.addingTimeInterval(5)))
        #expect(!store.recordFirstUse(id: issued.record.id, viewer: "com.example.other/2", now: t0.addingTimeInterval(9)),
                "2 回目は書かない")
        let r = store.record(id: issued.record.id)
        #expect(r?.firstUsedAt == t0.addingTimeInterval(5))
        #expect(r?.viewer == "com.example.viewer/1.0; format=1")
        #expect(!store.recordFirstUse(id: "no-such-id", viewer: nil))
        #expect(store.record(id: "no-such-id") == nil)
        // 保存され、読み直しても残る（Date の往復誤差に左右されないよう秒で比べる）。
        let reloaded = ViewerTokenStore(defaults: d).record(id: issued.record.id)
        #expect(abs((reloaded?.firstUsedAt?.timeIntervalSince1970 ?? 0) - t0.addingTimeInterval(5).timeIntervalSince1970) < 0.001)
        #expect(reloaded?.viewer == "com.example.viewer/1.0; format=1")
    }

    @Test func firstUseIsWrittenOnceUnderConcurrency() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let issued = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil, now: t0)
        let wins = Wins()
        let id = issued.record.id
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            if store.recordFirstUse(id: id, viewer: "com.example.viewer/\(i)") { wins.add() }
        }
        #expect(wins.value == 1)
        #expect(store.record(id: id)?.viewer?.hasPrefix("com.example.viewer/") == true)
    }

    @Test func storeKeepsOnlyTheSanitizedViewer() {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let store = ViewerTokenStore(defaults: d)
        let issued = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil, now: t0)
        store.recordFirstUse(id: issued.record.id, viewer: "com.example.viewer/1.0\u{7}\n; format=1 ", now: t0)
        #expect(store.record(id: issued.record.id)?.viewer == "com.example.viewer/1.0; format=1")
        let other = store.issue(libraryUUID: "LIB-1", bookID: 8, issuer: .sharedServer, lockCredential: nil, now: t0)
        store.recordFirstUse(id: other.record.id, viewer: "  ", now: t0)
        #expect(store.record(id: other.record.id)?.firstUsedAt == t0, "名乗りが空でも使ったことは記録する")
        #expect(store.record(id: other.record.id)?.viewer == nil)
    }

    /// v2 のビルドが保存した記録（`firstUsedAt`・`viewer` が無い JSON）も読める。
    /// 読めないと `init` が記録を空にし、配った参照ファイルのトークンが全部 401 になる。
    @Test func recordsSavedByV2StillDecode() throws {
        let (d, n) = freshDefaults(); defer { TemporaryDefaults.remove(suiteName: n) }
        let v2 = """
        [{"id":"R1","tokenHash":"\(ViewerTokenStore.hash("T"))","libraryUUID":"LIB-1","bookID":7,\
        "issuer":"sharedServer","issuedAt":0,"expiresAt":2000000000,"issuedByGrantID":"g"}]
        """
        d.set(Data(v2.utf8), forKey: ViewerTokenStore.defaultsKey)
        let store = ViewerTokenStore(defaults: d)
        let r = try #require(store.record(id: "R1"))
        #expect(r.firstUsedAt == nil)
        #expect(r.viewer == nil)
        #expect(r.issuedByGrantID == "g")
        #expect(r.lockFingerprint == nil)
        guard case .valid = store.lookup(token: "T", issuer: .sharedServer) else {
            Issue.record("v2 の記録のトークンが通らない"); return
        }
    }
}

/// 本の鍵は（発行者・書庫・本・中継）ごとに 8 本、発行者ごとに 128 本、全体で 1024 本まで持つ。
/// 超えて出すと、その単位でいちばん古い鍵から無効になる。
@Suite("Viewer tokens are capped per unit, per issuer and overall")
struct ViewerTokenLimitTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func isValid(_ store: ViewerTokenStore, _ issued: IssuedViewerToken) -> Bool {
        if case .valid = store.lookup(token: issued.token, issuer: issued.record.issuer, now: t0) { return true }
        return false
    }

    @Test func capsAre8PerUnit128PerPrincipalAnd1024Overall() {
        #expect(ViewerTokenStore.maxTokensPerUnit == 8)
        #expect(ViewerTokenStore.maxTokensPerPrincipal == 128)
        #expect(ViewerTokenStore.maxTokens == 1024)
    }

    @Test func issueBeyondUnitCapDropsTheOldestOfThatBook() {
        let temp = TemporaryDefaults("viewer-token-cap-unit"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let cap = ViewerTokenStore.maxTokensPerUnit
        var issued: [IssuedViewerToken] = []
        for _ in 0..<cap {
            issued.append(store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer,
                                      lockCredential: nil, issuedByGrantID: "ga", now: t0))
        }
        #expect(isValid(store, issued[0]))
        issued.append(store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer,
                                  lockCredential: nil, issuedByGrantID: "ga", now: t0))
        #expect(store.lookup(token: issued[0].token, issuer: .sharedServer, now: t0) == .unknown)
        #expect(isValid(store, issued[1]))
        #expect(isValid(store, issued[cap]))
        #expect(store.allRecords().count == cap)
        // 保存先にも上限の数だけが残る。
        #expect(ViewerTokenStore(defaults: temp.defaults).allRecords().count == cap)
    }

    @Test func tokensOfOtherUnitsAreKept() {
        let temp = TemporaryDefaults("viewer-token-cap-others"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let others = [
            store.issue(libraryUUID: "LIB-1", bookID: 8, issuer: .sharedServer, lockCredential: nil,
                        issuedByGrantID: "ga", now: t0),
            store.issue(libraryUUID: "LIB-2", bookID: 7, issuer: .sharedServer, lockCredential: nil,
                        issuedByGrantID: "ga", now: t0),
            store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .localEndpoint, lockCredential: nil, now: t0),
            store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil,
                        issuedByGrantID: "gb", now: t0),
        ]
        for _ in 0...ViewerTokenStore.maxTokensPerUnit {
            _ = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .sharedServer, lockCredential: nil,
                            issuedByGrantID: "ga", now: t0)
        }
        for o in others { #expect(isValid(store, o)) }
    }

    /// 中継の鍵は書庫・本が見張りの値で共通なので、中継ごとに数える（9 本出しても最初の鍵が残る）。
    @Test func relayTokensAreCountedPerRelay() {
        let temp = TemporaryDefaults("viewer-token-cap-relay"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        var issued: [IssuedViewerToken] = []
        for _ in 0...ViewerTokenStore.maxTokensPerUnit {
            issued.append(store.issue(libraryUUID: ViewerTokenRecord.relaySentinelLibraryUUID,
                                      bookID: ViewerTokenRecord.relaySentinelBookID, issuer: .localEndpoint,
                                      lockCredential: nil, relayID: UUID().uuidString, now: t0))
        }
        for i in issued { #expect(isValid(store, i)) }
    }

    /// 1 つの grant がたくさんの本に出しても、消えるのはその grant の古い鍵だけ。
    /// ほかの grant の鍵・この Mac の口の本の鍵・中継の鍵は残る。
    @Test func issueBeyondPrincipalCapDropsOnlyThatPrincipalsOldest() {
        let temp = TemporaryDefaults("viewer-token-cap-principal"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let others = [
            store.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .sharedServer, lockCredential: nil,
                        issuedByGrantID: "gb", now: t0),
            store.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .localEndpoint, lockCredential: nil, now: t0),
            store.issue(libraryUUID: ViewerTokenRecord.relaySentinelLibraryUUID,
                        bookID: ViewerTokenRecord.relaySentinelBookID, issuer: .localEndpoint,
                        lockCredential: nil, relayID: UUID().uuidString, now: t0),
        ]
        let cap = ViewerTokenStore.maxTokensPerPrincipal
        var issued: [IssuedViewerToken] = []
        for i in 0...cap {
            issued.append(store.issue(libraryUUID: "LIB-1", bookID: i + 1, issuer: .sharedServer,
                                      lockCredential: nil, issuedByGrantID: "ga", now: t0))
        }
        #expect(store.lookup(token: issued[0].token, issuer: .sharedServer, now: t0) == .unknown)
        #expect(isValid(store, issued[1]))
        #expect(isValid(store, issued[cap]))
        for o in others { #expect(isValid(store, o)) }
        #expect(store.allRecords().filter { $0.issuedByGrantID == "ga" }.count == cap)
    }

    /// 固定トークンで出した鍵は、提示したトークンごとの組で数える。読み取りの固定トークンで 129 本出しても、
    /// 編集の固定トークンで出した鍵とアプリが手元で出した鍵は残る。
    @Test func fixedTokenIssuanceIsCountedPerPresentedToken() {
        let temp = TemporaryDefaults("viewer-token-cap-fixed"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let readBucket = ViewerTokenStore.fixedTokenBucket("READ-FIXED")
        let editBucket = ViewerTokenStore.fixedTokenBucket("EDIT-FIXED")
        let fromEdit = store.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .localEndpoint, lockCredential: nil,
                                   issuerBucket: editBucket, now: t0)
        let fromApp = store.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .localEndpoint, lockCredential: nil, now: t0)
        let cap = ViewerTokenStore.maxTokensPerPrincipal
        var fromRead: [IssuedViewerToken] = []
        for i in 0...cap {
            fromRead.append(store.issue(libraryUUID: "LIB-1", bookID: i + 1, issuer: .localEndpoint,
                                        lockCredential: nil, issuerBucket: readBucket, now: t0))
        }
        #expect(store.lookup(token: fromRead[0].token, issuer: .localEndpoint, now: t0) == .unknown)
        #expect(isValid(store, fromRead[1]))
        #expect(isValid(store, fromEdit))
        #expect(isValid(store, fromApp))
        #expect(fromRead[0].record.issuerBucket == readBucket)
        #expect(!readBucket.contains("READ-FIXED"))
    }

    /// 発行者の組を持たない前のビルドの記録も読め、アプリが手元で出した鍵と同じ組で数える。
    @Test func recordsWithoutIssuerBucketLoadAsTheAppBucket() throws {
        let temp = TemporaryDefaults("viewer-token-cap-legacy-records"); defer { temp.remove() }
        let seed = ViewerTokenStore(defaults: temp.defaults)
        let old = seed.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .localEndpoint, lockCredential: nil, now: t0)
        // Strip the new key to mimic a record saved by an earlier build.
        let raw = try #require(temp.defaults.data(forKey: ViewerTokenStore.defaultsKey))
        var array = try #require(try JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
        array = array.map { var d = $0; d.removeValue(forKey: "issuerBucket"); return d }
        #expect(!String(decoding: try JSONSerialization.data(withJSONObject: array), as: UTF8.self)
            .contains("issuerBucket"))
        temp.defaults.set(try JSONSerialization.data(withJSONObject: array), forKey: ViewerTokenStore.defaultsKey)

        let store = ViewerTokenStore(defaults: temp.defaults, maxTokensPerUnit: 8, maxTokensPerPrincipal: 2,
                                     maxTokens: 100)
        #expect(isValid(store, old))
        #expect(store.record(id: old.record.id)?.issuerBucket == nil)
        // A fixed-token issuer does not displace it; the app bucket does.
        for i in 0..<3 {
            _ = store.issue(libraryUUID: "LIB-1", bookID: i + 2, issuer: .localEndpoint, lockCredential: nil,
                            issuerBucket: ViewerTokenStore.fixedTokenBucket("READ-FIXED"), now: t0)
        }
        #expect(isValid(store, old))
        for i in 0..<2 {
            _ = store.issue(libraryUUID: "LIB-1", bookID: i + 10, issuer: .localEndpoint, lockCredential: nil, now: t0)
        }
        #expect(store.lookup(token: old.token, issuer: .localEndpoint, now: t0) == .unknown)
    }

    /// この Mac の口の本の鍵が発行者の上限に達しても、中継の鍵は別の組なので消えない（逆も同じ）。
    @Test func relayAndLocalBookTokensDoNotDropEachOther() {
        let temp = TemporaryDefaults("viewer-token-cap-relay-local"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults, maxTokensPerUnit: 8, maxTokensPerPrincipal: 3,
                                     maxTokens: 100)
        let relay = store.issue(libraryUUID: ViewerTokenRecord.relaySentinelLibraryUUID,
                                bookID: ViewerTokenRecord.relaySentinelBookID, issuer: .localEndpoint,
                                lockCredential: nil, relayID: UUID().uuidString, now: t0)
        let local = store.issue(libraryUUID: "LIB-1", bookID: 1, issuer: .localEndpoint, lockCredential: nil, now: t0)
        for i in 0..<4 {
            _ = store.issue(libraryUUID: "LIB-1", bookID: i + 2, issuer: .localEndpoint, lockCredential: nil, now: t0)
        }
        #expect(isValid(store, relay))
        #expect(store.lookup(token: local.token, issuer: .localEndpoint, now: t0) == .unknown)
        let local2 = store.issue(libraryUUID: "LIB-1", bookID: 9, issuer: .localEndpoint, lockCredential: nil, now: t0)
        for _ in 0..<4 {
            _ = store.issue(libraryUUID: ViewerTokenRecord.relaySentinelLibraryUUID,
                            bookID: ViewerTokenRecord.relaySentinelBookID, issuer: .localEndpoint,
                            lockCredential: nil, relayID: UUID().uuidString, now: t0)
        }
        #expect(!isValid(store, relay))
        #expect(isValid(store, local2))
    }

    /// 全体の上限は歯止め。多くの発行者で埋まったら、全体でいちばん古い鍵から消す（上限は試験用に小さくする）。
    @Test func issueBeyondOverallCapDropsTheOldest() {
        let temp = TemporaryDefaults("viewer-token-cap-overall"); defer { temp.remove() }
        let cap = 10
        let store = ViewerTokenStore(defaults: temp.defaults, maxTokensPerUnit: 8, maxTokensPerPrincipal: 4,
                                     maxTokens: cap)
        var issued: [IssuedViewerToken] = []
        for i in 0...cap {
            issued.append(store.issue(libraryUUID: "LIB-1", bookID: i + 1, issuer: .sharedServer,
                                      lockCredential: nil, issuedByGrantID: "g\(i)", now: t0))
        }
        #expect(store.lookup(token: issued[0].token, issuer: .sharedServer, now: t0) == .unknown)
        #expect(isValid(store, issued[1]))
        #expect(isValid(store, issued[cap]))
        #expect(store.allRecords().count == cap)
    }

    /// 前のビルドで上限より多く保存していても、次の発行で上限まで詰める（古いものから）。
    @Test func storedRecordsOverTheCapAreTrimmedOnNextIssue() throws {
        let temp = TemporaryDefaults("viewer-token-cap-stored"); defer { temp.remove() }
        let seed = ViewerTokenStore(defaults: temp.defaults)
        let cap = ViewerTokenStore.maxTokensPerUnit
        var records: [ViewerTokenRecord] = []
        for _ in 0..<(cap + 3) {
            records.append(seed.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .localEndpoint,
                                      lockCredential: nil, relayID: nil, now: t0).record)
        }
        // 上限を掛けない形で保存先を書き直す（上限より多い保存を作る）。
        temp.defaults.set(try JSONEncoder().encode(records), forKey: ViewerTokenStore.defaultsKey)
        let store = ViewerTokenStore(defaults: temp.defaults)
        #expect(store.allRecords().count == cap + 3)
        let newest = store.issue(libraryUUID: "LIB-1", bookID: 7, issuer: .localEndpoint,
                                 lockCredential: nil, now: t0)
        let kept = store.allRecords().map(\.id)
        #expect(kept.count == cap)
        #expect(kept.last == newest.record.id)
        #expect(!kept.contains(records[0].id))
        #expect(kept.contains(records[cap + 2].id))
    }
}
