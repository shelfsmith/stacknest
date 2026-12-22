// SPDX-License-Identifier: MIT

/// 上限で断った応答の `error.code`。サーバとクライアントが同じ一覧を使う。
public enum RequestLimitCode: String, CaseIterable, Sendable {
    case busy
    case tooManyValues = "too_many_values"
    case tooManyConditions = "too_many_conditions"
    case valueTooLong = "value_too_long"
    case tooManyShelves = "too_many_shelves"
    case scanInProgress = "scan_in_progress"
    case imageTooLarge = "image_too_large"

    /// これらの code が付く応答の状態。クライアントは、この状態の本文だけを読む。
    public static let statuses: Set<Int> = [400, 409, 413, 503]

    /// `busy` の `Retry-After` の秒数。サーバの既定で、見出しが無いときにクライアントが待つ長さでもある。
    public static let defaultRetryAfterSeconds = 2
}
