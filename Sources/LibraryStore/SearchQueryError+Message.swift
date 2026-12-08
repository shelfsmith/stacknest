// SPDX-License-Identifier: MIT
import StackNestL10n

extension SearchQueryError {
    /// 文に添える利用者の書いた中身（壊れたパターン・知らない列名）。無ければ空。
    public var detail: String {
        switch self {
        case .invalidPattern(let s), .unknownField(let s): s
        case .emptyPattern, .patternTooLong, .timedOut, .pathNotAllowed: ""
        }
    }

    /// 人の読む文（今の言語。サーバの処理中は `Accept-Language` の言語）。
    /// 文の出どころは `L10n.searchQueryErrorMessage` 1 つ（ここは引き渡すだけで文を持たない）。
    public var localizedMessage: String {
        L10n.searchQueryErrorMessage(code: code, detail: detail)
    }
}
