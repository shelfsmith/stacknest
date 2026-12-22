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
}
