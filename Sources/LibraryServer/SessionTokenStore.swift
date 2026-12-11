// SPDX-License-Identifier: MIT
import Foundation
import AppCore

/// G23 (#9/#10): イベントの購読（`GET /api/v1/events`）のクエリに載せる短命トークン。
///
/// `EventSource` はカスタムヘッダを送れないため、購読の鍵だけは URL に置く。そこには永続の grant token ではなく、
/// ヘッダで認証した `POST /session` で交換した短命のセッションの鍵を載せる（`BearerAuthMiddleware` はほかの道の
/// クエリの鍵を受けない）。
///
/// 設計は `LibraryTokenStore`（ロック庫の書庫の鍵）と同じ: TTL 付き・メモリのみ・サーバ再起動で失効。
actor SessionTokenStore {
    private struct Entry {
        let grantToken: String
        /// 上限を数える組（`bucket(grantToken:grantID:)`）。
        let bucket: String
        /// 発行の順番（大きいほど新しい）。上限を超えたときに古いものから消すのに使う。
        let sequence: UInt64
        let expiresAt: ContinuousClock.Instant
    }
    private var entries: [String: Entry] = [:]
    private var nextSequence: UInt64 = 0
    private let ttl: Duration
    /// 今の時刻。既定は実時間（`ContinuousClock.now`）。試験では手で進める時計を差し込む。
    private let now: @Sendable () -> ContinuousClock.Instant

    /// 既定 TTL（秒）。`SessionReply.expiresIn` としてクライアントへ返す値と共有する。
    static let defaultTTLSeconds = 30 * 60

    init(ttl: Duration = .seconds(defaultTTLSeconds),
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.ttl = ttl
        self.now = now
    }

    /// 1 つの grant（固定トークンの接続は 1 つの固定トークン）が同時に持てるセッションの鍵の数。
    /// 超えて発行したら、その組のいちばん古い鍵を消す。
    static let maxTokensPerGrant = 128

    /// grant token に対する短命トークンを発行する。`grantID` は発行した接続の grant の id（`context.grantID`）。
    func issue(grantToken: String, grantID: String) -> String {
        entries = entries.filter { $0.value.expiresAt > now() }   // 期限切れ掃除
        let token = UUID().uuidString + "-" + UUID().uuidString
        let bucket = Self.bucket(grantToken: grantToken, grantID: grantID)
        entries[token] = Entry(grantToken: grantToken, bucket: bucket, sequence: nextSequence,
                               expiresAt: now() + ttl)
        nextSequence += 1
        // Keep only the newest tokens of this bucket.
        let ofGrant = entries.filter { $0.value.bucket == bucket }
        if ofGrant.count > Self.maxTokensPerGrant {
            let oldest = ofGrant.sorted { $0.value.sequence < $1.value.sequence }
                .prefix(ofGrant.count - Self.maxTokensPerGrant)
            for (key, _) in oldest { entries.removeValue(forKey: key) }
        }
        return token
    }

    /// 上限を数える組。grant の接続は grant の id。固定トークンの接続（`"legacy"`）は、どの固定トークンかで
    /// 分ける（読み取りの鍵の発行が編集の鍵のセッションを押し出さないように）。鍵の平文ではなく、ハッシュの先頭を使う。
    static func bucket(grantToken: String, grantID: String) -> String {
        guard grantID == "legacy" else { return "grant:" + grantID }
        return "legacy:" + ViewerTokenStore.hash(grantToken).prefix(16)
    }

    /// 有効なら元の grant token を返す。期限切れ／未知は nil。
    func resolve(_ session: String) -> String? {
        guard let e = entries[session], e.expiresAt > now() else { return nil }
        return e.grantToken
    }
}
