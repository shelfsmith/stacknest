// SPDX-License-Identifier: MIT
import Foundation
import CryptoKit
import StackNestViewerKitCore

/// G60: 本専用の読み取りトークンを、どの口が発行したか。
/// 発行した口とは別の口では使えない（共有サーバで出したトークンは 127.0.0.1 の口で通らず、逆も同じ）。
public enum ViewerTokenIssuer: String, Codable, Sendable, CaseIterable {
    /// ネットワーク共有のサーバ（`ServerController`）。
    case sharedServer
    /// この Mac の中だけの口（127.0.0.1・`LocalControlController`）。
    case localEndpoint
}

/// G60: 発行した本専用トークン 1 件の記録。**トークンの平文は持たない**（`tokenHash` だけ）。
public struct ViewerTokenRecord: Codable, Sendable, Equatable {
    public let id: String
    /// トークンの SHA-256（16 進）。
    public let tokenHash: String
    public let libraryUUID: String
    public let bookID: Int
    public let issuer: ViewerTokenIssuer
    public let issuedAt: Date
    public let expiresAt: Date
    /// 発行したときに解錠していたロックの世代（`ViewerTokenStore.lockFingerprint(for:)`）。
    /// 施錠していない書庫で発行したら nil。施錠庫では、これが今の世代と一致するときだけその本を通す
    /// （パスワードを変えたら、それ以前に出したトークンでは読めなくなる・G25d の書庫トークンと同じ考え方）。
    public let lockFingerprint: String?
    /// 発行した接続のグラントの id（共有サーバの `POST …/viewer-token`）。認証のたびにこのグラントが
    /// 今もあり、その書庫を scope に含むことを確かめる（グラントの削除・scope の縮小で即時に失効）。
    /// アプリが手元で出したもの（127.0.0.1 の口用）と固定トークンで出したものは nil（グラントに結び付かない）。
    public let issuedByGrantID: String?
    /// G60 v3（spec §5.8・試用）: 中継の鍵なら、その中継の `relayID`（`ViewerRelayRegistry`）。本の鍵は nil。
    /// 中継の鍵は 127.0.0.1 の口の `/api/v1/relay/{relayID}/…` の 4 つの道だけを通る。
    /// v2・v3 で保存した記録にはこのキーが無い（合成のデコードは Optional を `decodeIfPresent` で読むので nil になる）。
    /// 中継より前のビルドに戻すと、そのビルドは `relayID` を知らないので中継の鍵を本の鍵として扱うが、記録の
    /// `libraryUUID`/`bookID` は見張り用の値（`relaySentinelLibraryUUID`・`relaySentinelBookID`）なので、
    /// どの本の道にも通らない。新しいビルドは起動時に孤児の中継の鍵を消す（`removeRelayTokens`）。
    public let relayID: String?
    /// G60（Codex P1・2 回目）: 発行したときの本の印（`bookStamp(dateAdded:)`）。本の番号は使い回されうる
    /// （`INTEGER PRIMARY KEY`。いちばん大きい番号の本を消すと、次に取り込んだ本に同じ番号が付く）ので、本の道は
    /// この印が今の本の印と一致するときだけ通す（違えば 401）。中継の鍵（本の道を通らない）と、この印を持つ前に
    /// 保存した記録は nil で、nil の本の鍵は本の道を通らない。
    public let bookStamp: String?
    /// G60 v3: 初めて認証に通った日時（まだなら nil）。一度書いたら変えない（spec §5.7）。
    /// v2 で保存した記録にはこのキーが無いので、既定 nil の `var` にして合成のデコードで読めるようにする。
    public internal(set) var firstUsedAt: Date? = nil
    /// 固定トークンの接続で発行したときの、発行者の組（`ViewerTokenStore.fixedTokenBucket(_:)`。秘密ではない）。
    /// グラントで発行したもの・アプリが手元で出したもの・この項目より前に保存した記録は nil。
    /// 発行者ごとの上限を数えるのに使う。
    public internal(set) var issuerBucket: String? = nil
    /// G60 v3: 初めて通った要求の名乗り（`X-StackNest-Viewer`・`StackNestViewerIdentification.sanitizeForStorage` 済み）。無ければ nil。
    public internal(set) var viewer: String? = nil

    /// G60 v3（M-3）: 中継の鍵の記録の `libraryUUID`。本物の書庫の UUID（UUID 形式）には決して一致しない見張り用の値。
    /// 中継の鍵の実際の書庫・本は `ViewerRelayTarget`（メモリ）にだけあり、この記録には持たない
    /// （中継より前のビルドが本の鍵として解釈しても、本物の本の道に通らない）。
    public static let relaySentinelLibraryUUID = "relay"
    /// G60 v3（M-3）: 中継の鍵の記録の `bookID`。本の id は 1 から振られるので 0 は実在しない。
    public static let relaySentinelBookID = 0

    /// G60（Codex P1・2 回目）: 本の印。書庫の DB の追加日時を秒に切り捨てた値（発行と照合の両方が DB の値から作る。
    /// 秒にするのは、取り込んだ直後の手元の値と DB に入った値で秒未満が違っても同じ印にするため）。
    public static func bookStamp(dateAdded: Date) -> String {
        "added:\(Int64(dateAdded.timeIntervalSince1970.rounded(.down)))"
    }
}

/// G60: 発行の結果。平文の `token` は呼び出し元へ 1 度だけ渡し、保存しない。
public struct IssuedViewerToken: Sendable, Equatable {
    public let token: String
    public let record: ViewerTokenRecord
}

/// 平文のトークンを print・dump・失敗メッセージ・ログへ出さない。
extension IssuedViewerToken: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "IssuedViewerToken(expiresAt: \(record.expiresAt), book: \(record.libraryUUID)/\(record.bookID), token: <redacted>)"
    }
    public var debugDescription: String { description }
}

/// G60: 提示されたトークンの照合結果。
public enum ViewerTokenLookup: Sendable, Equatable {
    case valid(ViewerTokenRecord)
    /// 期限が切れている（サーバは 401 を返す＝ビューアは「StackNest から開き直して」を出す）。
    case expired
    /// 知らない、または別の口で発行したトークン。
    case unknown
}

/// G60: 本専用の読み取りトークンの保存先（spec §5.1）。
///
/// - 保存はハッシュだけ。UserDefaults のキー `viewer_tokens` に JSON で置き、再起動後も有効。
/// - 有効期限は 30 日。同じ本を開き直すたびに新しいトークンを出す。古いものは期限まで有効だが、
///   単位ごと（`maxTokensPerUnit`）・発行者ごと（`maxTokensPerPrincipal`）・全体（`maxTokens`）の数を
///   超えたら古いものから消す。
/// - 期限切れは、発行のたびと起動時（`pruneExpired`）に掃除する。
///
/// 共有サーバ・127.0.0.1 の口・アプリの直接発行が**同じインスタンス（`shared`）**を使う。
/// 照合はページを 1 枚取るたびに走るので、記録はメモリに持ち、書き込みのときだけ UserDefaults へ書き出す。
///
/// `@unchecked Sendable`: 可変の `records` への出入りはすべて `NSLock` で直列化している
/// （`InMemoryGrantRepository` と同じ形）。`UserDefaults` はスレッドセーフ。
public final class ViewerTokenStore: @unchecked Sendable {
    public static let defaultsKey = "viewer_tokens"
    /// 有効期限（30 日）。
    public static let lifetime: TimeInterval = 30 * 24 * 60 * 60
    public static let shared = ViewerTokenStore()
    /// 1 つの単位（発行者・書庫・本・中継）が同時に持てる鍵の数。超えて発行したら、その単位のいちばん古い鍵を消す。
    /// 中継の鍵は書庫・本が見張りの値で共通なので、中継ごとに別の単位になる。
    public static let maxTokensPerUnit = 8
    /// 1 つの発行者が、すべての本を通して同時に持てる鍵の数。超えて発行したら、その発行者のいちばん古い鍵を消す。
    /// 発行者は、発行した口と次の組: グラントで発行したものはグラントの id、固定トークンで発行したものは
    /// 提示したトークン（`issuerBucket`）、アプリが手元で出した本の鍵、中継の鍵（中継の鍵どうしで 1 つの組）。
    public static let maxTokensPerPrincipal = 128
    /// 保存先全体で持てる鍵の数（多くの発行者が埋めたときの歯止め）。超えて発行したら、全体でいちばん古い鍵を消す。
    public static let maxTokens = 1024

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var records: [ViewerTokenRecord]
    private let unitLimit: Int
    private let principalLimit: Int
    private let totalLimit: Int

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, maxTokensPerUnit: Self.maxTokensPerUnit,
                  maxTokensPerPrincipal: Self.maxTokensPerPrincipal, maxTokens: Self.maxTokens)
    }

    /// 上限を差し替える（試験用。本番は既定の値を使う）。
    init(defaults: UserDefaults, maxTokensPerUnit: Int, maxTokensPerPrincipal: Int, maxTokens: Int) {
        self.defaults = defaults
        self.unitLimit = maxTokensPerUnit
        self.principalLimit = maxTokensPerPrincipal
        self.totalLimit = maxTokens
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([ViewerTokenRecord].self, from: data) {
            records = decoded
        } else {
            records = []
        }
    }

    /// 固定トークンの接続の組の名前。提示したトークンの SHA-256 の先頭 16 桁に接頭辞を付けたもの（平文は持たない）。
    public static func fixedTokenBucket(_ token: String) -> String {
        "legacy:" + hash(token).prefix(16)
    }

    /// トークンの SHA-256（16 進・小文字）。
    public static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// ロックの世代（書庫に保存されたロックのハッシュ）を、さらにハッシュしたもの。nil なら nil。
    /// ロックのハッシュそのものを UserDefaults へ写さないために、接頭辞を付けて SHA-256 を取る。
    public static func lockFingerprint(for credential: String?) -> String? {
        guard let credential else { return nil }
        return hash("stacknest-lock:" + credential)
    }

    /// 新しいトークンを出す。期限切れの記録はここでも掃除する。
    /// - Parameter issuedByGrantID: 発行した接続のグラントの id。グラントに結び付けないなら nil。
    /// - Parameter relayID: 中継の鍵なら、その中継の id（`ViewerRelayRegistry.register` の戻り値）。本の鍵は nil。
    /// - Parameter bookStamp: 本の鍵なら、その本の印（`ViewerTokenRecord.bookStamp(dateAdded:)`）。無い本の鍵は本の道を通らない。
    /// - Parameter issuerBucket: 固定トークンの接続で発行するなら `fixedTokenBucket(_:)` の値。ほかは nil。
    public func issue(libraryUUID: String, bookID: Int, bookStamp: String? = nil, issuer: ViewerTokenIssuer,
                      lockCredential: String?, issuedByGrantID: String? = nil,
                      issuerBucket: String? = nil,
                      relayID: String? = nil,
                      now: Date = Date()) -> IssuedViewerToken {
        let token = ServerPreferences.generateToken()
        var record = ViewerTokenRecord(
            id: UUID().uuidString,
            tokenHash: Self.hash(token),
            libraryUUID: libraryUUID,
            bookID: bookID,
            issuer: issuer,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(Self.lifetime),
            lockFingerprint: Self.lockFingerprint(for: lockCredential),
            issuedByGrantID: issuedByGrantID,
            relayID: relayID,
            bookStamp: bookStamp)
        record.issuerBucket = issuerBucket
        lock.withLock {
            records.removeAll { $0.expiresAt <= now }
            // `records` is kept in issue order, so the front is the oldest.
            let unit = Self.unit(of: record)
            dropOldestLocked(keeping: unitLimit - 1) { Self.unit(of: $0) == unit }
            let principal = Self.principal(of: record)
            dropOldestLocked(keeping: principalLimit - 1) { Self.principal(of: $0) == principal }
            records.append(record)
            if records.count > totalLimit {
                records.removeFirst(records.count - totalLimit)
            }
            persistLocked()
        }
        return IssuedViewerToken(token: token, record: record)
    }

    /// 提示されたトークンを照合する。記録は変えない（掃除は `issue`／`pruneExpired`）。
    /// 比較はハッシュ同士で行う。ハッシュの比較時間から分かるのはハッシュの先頭だけで、
    /// トークンそのものは推測できない。
    public func lookup(token: String, issuer: ViewerTokenIssuer, now: Date = Date()) -> ViewerTokenLookup {
        let presented = Self.hash(token)
        return lock.withLock {
            guard let r = records.first(where: { $0.tokenHash == presented && $0.issuer == issuer }) else {
                return .unknown
            }
            return r.expiresAt > now ? .valid(r) : .expired
        }
    }

    /// 期限切れの記録を消す。消した件数を返す。起動時に呼ぶ。
    @discardableResult
    public func pruneExpired(now: Date = Date()) -> Int {
        lock.withLock {
            let before = records.count
            records.removeAll { $0.expiresAt <= now }
            let removed = before - records.count
            if removed > 0 { persistLocked() }
            return removed
        }
    }

    /// G60 v3（spec §5.8・試用）: 中継の鍵のうち、中継の記録（メモリ）がもう無いものを消す。消した件数を返す。
    /// 起動時に呼ぶ（中継の記録は終了で消えるので、前回までの中継の鍵は使えない＝孤児。残すと保存先が太り、
    /// 中継より前のビルドに戻したときに本の鍵として読まれうる）。
    /// `isLive` は保存先の鍵を握ったまま呼ぶ。App は中継を登録してから鍵を出すので、起動の直後に開いた本の
    /// 中継の鍵を消すことはない（`ViewerRelayRegistry` は保存先の鍵を取らないので、鍵の順序で詰まらない）。
    @discardableResult
    public func removeRelayTokens(keepingWhere isLive: (String) -> Bool) -> Int {
        lock.withLock {
            let before = records.count
            records.removeAll { record in
                guard let relayID = record.relayID else { return false }
                return !isLive(relayID)
            }
            let removed = before - records.count
            if removed > 0 { persistLocked() }
            return removed
        }
    }

    /// G60 v3: id で記録を引く（使用の照会と、App がローカルの本の確認に使う）。
    public func record(id: String) -> ViewerTokenRecord? {
        lock.withLock { records.first { $0.id == id } }
    }

    /// G60 v3: 初めて認証に通ったことを一度だけ記録する。書いたら true、既に書いてある・知らない id なら false。
    /// 確かめと書き込みを同じ鍵の中で行うので、同時に何本来ても書くのは 1 回。
    /// `viewer` はここでも `StackNestViewerIdentification.sanitizeForStorage` を通す（保存するのは整えた文字列だけ）。
    @discardableResult
    public func recordFirstUse(id: String, viewer: String?, now: Date = Date()) -> Bool {
        let cleaned = StackNestViewerIdentification.sanitizeForStorage(viewer)
        return lock.withLock {
            guard let i = records.firstIndex(where: { $0.id == id }), records[i].firstUsedAt == nil else {
                return false
            }
            records[i].firstUsedAt = now
            records[i].viewer = cleaned
            persistLocked()
            return true
        }
    }

    public func allRecords() -> [ViewerTokenRecord] {
        lock.withLock { records }
    }

    /// 上限を数える単位。
    private struct Unit: Equatable {
        let principal: Principal
        let libraryUUID: String
        let bookID: Int
        let relayID: String?
    }

    private static func unit(of record: ViewerTokenRecord) -> Unit {
        Unit(principal: principal(of: record), libraryUUID: record.libraryUUID,
             bookID: record.bookID, relayID: record.relayID)
    }

    /// 発行者ごとの上限を数える単位。中継の鍵は、同じ口の本の鍵とは別の組にする。
    /// `issuerBucket` が無い記録（アプリが手元で出したもの・前のビルドで保存したもの）は、グラントの無い同じ組。
    private struct Principal: Equatable {
        let issuer: ViewerTokenIssuer
        let grantID: String?
        let issuerBucket: String?
        let isRelay: Bool
    }

    private static func principal(of record: ViewerTokenRecord) -> Principal {
        Principal(issuer: record.issuer, grantID: record.issuedByGrantID, issuerBucket: record.issuerBucket,
                  isRelay: record.relayID != nil)
    }

    /// `matches` に当たる記録が `keeping` 件を超えていたら、古いものから消して `keeping` 件にする。
    /// `lock` を握った状態で呼ぶこと。
    private func dropOldestLocked(keeping: Int, where matches: (ViewerTokenRecord) -> Bool) {
        let hits = records.indices.filter { matches(records[$0]) }
        let excess = hits.count - max(keeping, 0)
        guard excess > 0 else { return }
        let drop = Set(hits.prefix(excess))
        records = records.indices.filter { !drop.contains($0) }.map { records[$0] }
    }

    /// `lock` を握った状態で呼ぶこと。
    private func persistLocked() {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
