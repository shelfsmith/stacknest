// SPDX-License-Identifier: MIT

/// 本の文字の項目に許す長さ（Unicode スカラー）。
public struct BookTextLimits: Sendable {
    /// 書名・作者・ジャンル・シリーズ・ネタ・キーワード A〜C。
    public var short: Int
    public var memo: Int

    public init(short: Int, memo: Int) {
        self.short = short
        self.memo = memo
    }
}
