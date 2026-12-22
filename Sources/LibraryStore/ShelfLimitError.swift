// SPDX-License-Identifier: MIT

/// 棚を作るときに、数の上限で断ったことを表す。
public enum ShelfLimitError: Error, Equatable, Sendable {
    /// 書庫の棚がもう上限まである。
    case tooMany
}
