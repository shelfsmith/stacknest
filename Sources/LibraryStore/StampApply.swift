// SPDX-License-Identifier: MIT
import Foundation

/// 4.2c-6a: 一括スタンプ適用のコア（サーバ/テスト共用）。
/// 各 book の当該マルチ値フィールドへ apply=append（`addToBookField`）/ clear=NULL（`clearBookField`）を
/// 適用する。両 DB メソッドが NFC 正規化・重複 skip・列 whitelist を担うため、ここは薄いループに徹する。
/// 全冊を 1 つのトランザクションで書くので、途中で投げたらどの本も変わらない。
/// 不正な field（スタンプ対象外）は `StampApplyError.invalidField`。戻り値=処理した book 件数。

public enum StampApplyError: Error, Equatable {
    case invalidField(String)
    /// 足すと項目が `limit`（Unicode スカラー）より長くなる本がある。
    case valueTooLong(limit: Int)
}

/// スタンプ対象として許可するマルチ値カラム（`StampField.dbColumn` 相当・author は対象外）。
private let stampAllowedColumns: Set<String> = ["genre", "neta", "keyword_a", "keyword_b", "keyword_c"]

/// - Parameter maxLength: 足した後の項目の長さの上限。nil なら見ない。値が変わらない本と `clear` には掛けない。
@discardableResult
public func applyStampToBooks(db: Database, field: String, value: String?, clear: Bool, bookIDs: [Int],
                              maxLength: Int? = nil) throws -> Int {
    guard stampAllowedColumns.contains(field) else { throw StampApplyError.invalidField(field) }
    let added = value.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
    guard clear || added != nil else { return 0 }
    try db.queue?.write { tx in
        for id in bookIDs {
            if clear {
                try Database.clearBookField(tx, id: id, column: field)
            } else if let added {
                _ = try Database.addToBookField(tx, id: id, column: field, value: added, maxLength: maxLength)
            }
        }
    }
    return bookIDs.count
}
