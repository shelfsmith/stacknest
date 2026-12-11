// SPDX-License-Identifier: MIT
import Foundation
import AppCore
import HTTPTypes
import Hummingbird
import LibraryServerAPI

/// ロック庫の短命ライブラリトークン管理（メモリのみ・サーバ再起動で失効 — spec §4）。
/// 加えて TTL（既定 24h・アクセスで延長しない単純期限 — 引き継ぎ(2)）で失効する。
actor LibraryTokenStore {
    /// G25d: `credential` は**発行時に認証した世代**（ロックハッシュ）。利用時に現行世代と突き合わせ、
    /// 一致しなければ失効させる。これが無いと、パスワード変更後も発行済みトークンが 24 時間有効なままになる。
    private struct Entry {
        let libraryUUID: String
        let credential: String
        /// 解錠した主体（`libraryPrincipal`。grant の id、固定トークンは鍵ごとの名前）。別の主体の接続では使えない。
        let principal: String
        /// 発行の順番（大きいほど新しい）。上限を超えたときに古いものから消すのに使う。
        let sequence: UInt64
        let expiresAt: ContinuousClock.Instant
    }
    private var tokens: [String: Entry] = [:]   // token -> entry
    private var nextSequence: UInt64 = 0
    private let ttl: Duration
    /// 今の時刻。既定は実時間（`ContinuousClock.now`）。試験では手で進める時計を差し込む。
    private let now: @Sendable () -> ContinuousClock.Instant

    init(ttl: Duration = .seconds(60 * 60 * 24),
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.ttl = ttl
        self.now = now
    }

    /// 1 つの主体が 1 つの書庫について同時に持てる鍵の数。超えて発行したら、その組のいちばん古い鍵を消す。
    static let maxTokensPerPrincipalAndLibrary = 128

    /// G25d: `credential` には**認証に使った世代**を渡すこと（現在値ではない）。
    /// `principal` は解錠した接続の主体（`context.libraryPrincipal`）。鍵はこの主体の接続でだけ通る。
    func issueToken(for libraryUUID: String, credential: String, principal: String) -> String {
        tokens = tokens.filter { $0.value.expiresAt > now() }   // 期限切れ掃除
        let token = UUID().uuidString + "-" + UUID().uuidString
        tokens[token] = Entry(libraryUUID: libraryUUID, credential: credential, principal: principal,
                              sequence: nextSequence, expiresAt: now() + ttl)
        nextSequence += 1
        // Keep only the newest tokens of this principal for this library.
        let ofUnit = tokens.filter { $0.value.principal == principal && $0.value.libraryUUID == libraryUUID }
        if ofUnit.count > Self.maxTokensPerPrincipalAndLibrary {
            let oldest = ofUnit.sorted { $0.value.sequence < $1.value.sequence }
                .prefix(ofUnit.count - Self.maxTokensPerPrincipalAndLibrary)
            for (key, _) in oldest { tokens.removeValue(forKey: key) }
        }
        return token
    }

    /// G25d: `currentCredential` は**利用時点の**ロックハッシュ。発行時の世代と一致しなければ無効。
    /// パスワードが変更（または解除）された時点で、発行済みトークンは自動的に失効する。
    /// `principal` が発行時の主体と違えば無効。
    func isValid(_ token: String, for libraryUUID: String, currentCredential: String?, principal: String) -> Bool {
        guard let e = tokens[token], e.libraryUUID == libraryUUID, e.principal == principal else { return false }
        guard let current = currentCredential, current == e.credential else { return false }
        return e.expiresAt > now()
    }

    /// G60: 有効なトークン（期限内・同じ書庫・同じ主体）が**発行時に認証した世代**を返す。未知・期限切れ・別の書庫・別の主体は nil。
    /// 現在の世代とは比べない。呼び出し側は `LibraryResolver.resolve` で現行と一致することを確かめた後に、
    /// この「検証した値」を使う（現在値を読み直すと、間のパスワード変更をすり抜ける）。
    func credential(for token: String, libraryUUID: String, principal: String) -> String? {
        guard let e = tokens[token], e.libraryUUID == libraryUUID, e.principal == principal,
              e.expiresAt > now() else { return nil }
        return e.credential
    }
}

/// ロック庫のライブラリトークンをリクエストから取り出す。`X-Library-Token` ヘッダだけを読む（クエリは読まない）。
func libraryToken(from request: Request) -> String? {
    request.headers[.init("X-Library-Token")!]
}

extension ServedLibrary {
    /// G62（spec §6.2・§6.9 Q6）: 施錠の世代を DB から読み、読めなければ `LibraryAccessError.unavailable`（503）にする。
    /// 施錠の門（`LibraryResolver.resolve`）と、施錠を自分で見る道（`POST …/unlock`・`POST|DELETE …/lock`）が使う。
    /// 読めないことを「施錠なし」や「パスワード違い」と取り違えないための 1 か所。
    func lockCredentialOrUnavailable() throws -> String? {
        do {
            return try readLockCredential()
        } catch {
            throw LibraryAccessError.unavailable
        }
    }
}

/// ライブラリ解決 + ロックゲートの共通ヘルパ。
struct LibraryResolver: Sendable {
    let dataSource: any LibraryServerDataSource
    let tokenStore: LibraryTokenStore

    /// uuid からライブラリを引き、施錠していれば鍵を検証する。
    /// 見つからない / スコープ外 → nil（404 相当）、ロック未解錠 → LibraryAccessError.locked（403）、
    /// 施錠の状態を読めない → LibraryAccessError.unavailable（503）。
    /// G62（spec §6.2）: 施錠の有無はスナップショットの `isLocked` ではなく **DB から 1 回読んだ値**で決め、
    /// 照合にもその値を使う（検証した値を使う規則・G25d）。返す書庫の `isLocked` はこの判定の結果にする。
    /// `scope`・`principal` は接続のもの（`context.scope`・`context.libraryPrincipal`）を必ず渡す（既定値は持たない）。
    /// 書庫の鍵が別の主体のものなら、鍵が無いのと同じく `LibraryAccessError.locked`。
    func resolve(uuid: String, libraryToken: String?, scope: GrantScope, principal: String,
                 viewerAccess: ViewerBookAccess? = nil) async throws -> ServedLibrary? {
        guard scope.allows(uuid) else { return nil }
        guard let lib = await dataSource.servedLibraries().first(where: { $0.uuid == uuid }) else {
            return nil
        }
        let credential = try lib.lockCredentialOrUnavailable()
        if let credential {
            if let viewerAccess {
                // G60: 本専用トークンは、その本に限って書庫のトークンなしで読める（ビューアに書庫の
                // トークンまで渡さないため）。ただし発行時に解錠していたロックの世代が今も現行であること。
                // パスワードを変えた・施錠前に発行した、のどちらでも通さない。
                guard viewerAccess.libraryUUID == uuid,
                      let issued = viewerAccess.lockFingerprint,
                      issued == ViewerTokenStore.lockFingerprint(for: credential) else {
                    throw LibraryAccessError.locked
                }
            } else {
                // G25d: 発行時に認証した世代が今も現行であることを要求する。
                guard let t = libraryToken,
                      await tokenStore.isValid(t, for: uuid, currentCredential: credential,
                                              principal: principal) else {
                    throw LibraryAccessError.locked
                }
            }
        }
        return lib.withLockState(credential != nil)
    }
}

/// ロック庫アクセスエラー。HTTPResponseError 適合により router が自動で応答を返す
/// （resolver を共有する全ルートハンドラで写像が効く）。
enum LibraryAccessError: Error, HTTPResponseError {
    case locked
    /// G62（spec §6.9・Q6 (a)）: 施錠の状態を DB から読めない（書庫を閉じた直後・読み取りの失敗）。503。
    case unavailable

    var status: HTTPResponse.Status {
        switch self {
        case .locked: .forbidden
        case .unavailable: .serviceUnavailable
        }
    }

    func response(from request: Request, context: some RequestContext) throws -> Response {
        // G25d: 施錠ゲートによる 403 であることをクライアントへ伝える。権限不足の 403 と区別が付かないと、
        // クライアントは「失効したライブラリトークンを捨てて解錠し直す」判断ができない
        // （逆に権限不足で捨てると、権限が無いだけの利用者を解錠フォームへ飛ばしてしまう）。
        // G62: 503 には付けない（施錠していない書庫で解錠の画面を出させない）。
        var headers = HTTPFields()
        if case .locked = self {
            headers[.init("X-Library-Locked")!] = "1"
        }
        return Response(status: status, headers: headers)
    }
}
