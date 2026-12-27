// SPDX-License-Identifier: MIT
import Foundation

public enum RemoteClientError: Error, Equatable, Sendable {
    case offline
    case timeout
    case unauthorized     // 401
    case forbidden        // 403（権限不足・接続先の設定など、下のどれでもないもの）
    /// 403 のうち、送ったパスワードが違ったもの（施錠の変更・解除では、今のパスワードを送っていないときも）。
    /// 0.18.5 以前のサーバは印を付けないので、パスワード違いでも `forbidden` になる。
    case wrongPassword
    case notFound         // 404
    case badRequest(String?)  // 400（サーバの詳細文言つき。例: 監視フォルダの不正パス）
    case server(Int)
    case decoding
    case badResponse
    /// G21 #4: in-flight リクエストが上位の Task キャンセルで打ち切られた（URLError.cancelled）。
    /// より新しい呼び出しに追い越されただけで、サーバ/ネットワークの異常ではない。
    case cancelled
    /// #12: サーバ応答が許容総受信量の上限を超えたため中断した（クライアント側 DoS 対策）。
    case responseTooLarge
    /// G25d: 403 のうち**施錠ゲートによる拒否**。保持しているライブラリトークンが失効したことを意味する
    /// （パスワード変更・施錠解除・TTL 切れ）。呼出側はトークンを捨てて解錠フォームを出し直すこと。
    /// 権限不足の 403 と区別するのは、後者でトークンを捨てると単に権限が無いだけの利用者を
    /// 解錠フォームへ飛ばしてしまうため。
    case libraryLocked
    /// G76: 検索の 400（本文の `code` が `searchQueryCodes` のどれか）。`message` はサーバが
    /// Accept-Language で訳した文で、そのまま画面に出す（文を手元で持ち直さない）。
    /// 赤い帯ではなく検索欄の近くに出すため `badRequest` と分ける。
    case searchQuery(code: String, message: String)
    /// 403 のうち、本文に機械が読める `code` が付いたもの（例 `path_operations_disabled`＝この口では
    /// ファイルの場所を指定する操作が許されていない）。`message` はサーバが Accept-Language で訳した文。
    /// 本文に code の無い 403 は今までどおり `forbidden`。
    case forbiddenWithReason(code: String, message: String)
    /// サーバが上限で断った（400・409・413・503 の本文の `code` が `RequestLimitCode` のどれか）。`message` は
    /// サーバが Accept-Language で訳した文で、そのまま画面に出す。`retryAfter` は `Retry-After` の秒数（無い・読めないなら nil）。
    case limited(code: String, message: String, retryAfter: TimeInterval?)
}

extension RemoteClientError {
    /// G76: 検索の 400 の `code`（`SearchQueryError.code` と同じ 6 つ）。
    public static let searchQueryCodes: Set<String> = [
        "invalid_pattern", "unknown_field", "empty_pattern",
        "pattern_too_long", "search_timed_out", "path_not_allowed",
    ]

    /// G25d: サーバが施錠ゲートで拒否したことを示すヘッダ。
    public static let libraryLockedHeader = "X-Library-Locked"

    /// 403 で断った理由を示すヘッダ。値が `password` ならパスワード違い（ほかの値は今のところ無い）。
    public static let refusalHeader = "X-StackNest-Refusal"

    /// 403 応答を、ヘッダの印と本文の `code` を見て `libraryLocked`・`wrongPassword`・`forbiddenWithReason`・`forbidden` に振り分ける。
    /// - Parameters:
    ///   - headers: 応答ヘッダ（キーの大文字小文字は問わない）。施錠ゲートの印は本文より先に見る。
    ///   - body: 応答の本文（`{"error":{"message","code"}}`）。code と message がそろうときだけ使う。
    public static func forbidden(headers: [String: String], body: Data? = nil) -> RemoteClientError {
        func value(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        if value(libraryLockedHeader) == "1" { return .libraryLocked }
        if value(refusalHeader) == "password" { return .wrongPassword }
        if let body, let decoded = try? JSONDecoder().decode(CodedBody.self, from: body),
           let code = decoded.error.code, !code.isEmpty,
           let message = decoded.error.message, !message.isEmpty {
            return .forbiddenWithReason(code: code, message: message)
        }
        return .forbidden
    }

    /// 誤りの本文の形（`SearchQueryErrorBody` と同じ。code の無い本文も読めるよう任意にする）。
    private struct CodedBody: Decodable {
        struct Inner: Decodable { let message: String?; let code: String? }
        let error: Inner
    }

    /// G54-S3e 最終レビュー: 巻送りの「隣接巻を尋ねる」呼び出し（`adjacentVolume`）が投げたエラーをどう扱うか。
    /// 呼び出し側（`RemoteLibraryState.resolveRemoteVolume` / `resolveRemoteEPUBSibling`）は
    /// これに従って分岐する（純粋な写像として切り出し、SPM でテストできるようにする）。
    public enum SiblingFetchOutcome: Equatable, Sendable {
        /// 錠の失効。呼び出し側が `presentRemoteError` で処理する（今までどおり）。
        case locked
        /// G74: 上位の Task 打ち切り（利用者の取り消し・追い越し）。G21 #4・G54-S3e では `.noSibling`
        /// （「次の巻なし」）に写していたが、それでは取り消しが「次の巻なし」に化けるので分ける。呼び手は何も表示しない。
        /// G74 Task 3a: これで `.noSibling` を返す入力が無くなったので、そのケースは消した。本当に次の巻が無いことは
        /// エラーではなく、成功した応答の `book: null` で分かる（呼び手の `guard let dto`）。
        case cancelled
        /// それ以外（オフライン・タイムアウト・サーバ障害・デコード失敗・`.notFound` 等）。本当の失敗であり
        /// 「次の巻なし」と黙って区別なく扱わない——「開けません」で留まる。
        /// G54-S3e smoke fix: `.notFound` は「該当なし」ではない——サーバは隣接巻なしを常に
        /// `200 { book: null }` で答える（`resolver.resolveBook` が book:null を返さず 404 を
        /// 投げるのは、書庫が閉じられた/共有が止まった、または本自体が無くなったときだけ）。
        /// これを「次の巻なし」に丸めると、利用者が「サーバ側を閉じた」ことが「次の巻なし」に
        /// 誤読され、巻送りが静かに終端扱いになってしまう。
        case unavailable
    }

    /// `SiblingFetchOutcome` へ分類する。
    public var siblingFetchOutcome: SiblingFetchOutcome {
        switch self {
        case .libraryLocked: return .locked
        case .cancelled: return .cancelled
        default: return .unavailable
        }
    }
}
