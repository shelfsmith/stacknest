// SPDX-License-Identifier: MIT
import Foundation
import AppCore

/// G23 (m4): grant の読み書きを 1 箇所へ集約する。
///
/// 従来は read が `config.grantsProvider`、write が `GrantStore`（UserDefaults.standard）直接
/// という非対称だった。テストは固定配列を read させつつ write は実 UserDefaults へ飛ぶため、
/// **CRUD が永続化に反映されたかを検証できなかった**。両方をこのプロトコル経由にすると、
/// テストでインメモリ実装を注入して読み書きの一貫性まで確認できる。
public protocol GrantRepository: Sendable {
    func all() -> [Grant]
    /// 同じ id が既にあれば置換、無ければ追加する。
    func upsert(_ grant: Grant)
    /// id の grant を 1 つの錠の中で読み、`mutate` で変えて書き、変えた後の値を返す。
    /// 無ければ何もせず nil。`mutate` が投げたときは書かない。
    func update(id: String, _ mutate: (inout Grant) throws -> Void) rethrows -> Grant?
    func delete(id: String)
}

/// 本番実装。既存の `GrantStore`（static API）を包む。
///
/// `@unchecked Sendable`: `UserDefaults` は `Sendable` に適合していないが、
/// [Apple のドキュメント](https://developer.apple.com/documentation/foundation/userdefaults)の
/// とおりスレッドセーフであり、本型は参照を保持して読み書きを委譲するだけで自前の可変状態を持たない。
public struct UserDefaultsGrantRepository: GrantRepository, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func all() -> [Grant] { GrantStore.list(defaults: defaults) }

    public func upsert(_ grant: Grant) { GrantStore.upsert(grant, defaults: defaults) }

    public func update(id: String, _ mutate: (inout Grant) throws -> Void) rethrows -> Grant? {
        try GrantStore.update(id: id, defaults: defaults, mutate)
    }

    public func delete(id: String) { GrantStore.delete(id: id, defaults: defaults) }
}

/// テスト用のインメモリ実装。
///
/// `@unchecked Sendable`: 可変状態 `grants` への出入りをすべて `NSLock` で直列化しているため
/// データ競合は起きないが、コンパイラはそれを検証できない。
public final class InMemoryGrantRepository: GrantRepository, @unchecked Sendable {
    private let lock = NSLock()
    private var grants: [Grant]

    public init(initial: [Grant]) { self.grants = initial }

    public func all() -> [Grant] { lock.withLock { grants } }

    public func upsert(_ grant: Grant) {
        lock.withLock { grants = grants.filter { $0.id != grant.id } + [grant] }
    }

    public func update(id: String, _ mutate: (inout Grant) throws -> Void) rethrows -> Grant? {
        try lock.withLock {
            guard let i = grants.firstIndex(where: { $0.id == id }) else { return nil }
            var g = grants[i]
            try mutate(&g)
            grants[i] = g
            return g
        }
    }

    public func delete(id: String) {
        lock.withLock { grants = grants.filter { $0.id != id } }
    }
}
