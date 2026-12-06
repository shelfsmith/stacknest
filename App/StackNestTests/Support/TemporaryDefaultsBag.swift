// SPDX-License-Identifier: MIT
// App の試験だけの補助（`TestSupport.swift` は SPM の写しなので、写しに無いものはここに置く）。
import Foundation

/// 試験のスイートの実体が持つ、使い捨ての `UserDefaults` の入れ物。
///
/// `make()` などの組み立ての補助が試験ごとに suite を作る形では、試験の 1 つ 1 つに `defer` を
/// 書き足す代わりに、スイートの実体（Swift Testing は試験ごとに作り、終わると捨てる）にこれを持たせる。
/// 実体が捨てられたとき（試験の終わり）に、作った suite をすべて消す。
final class TemporaryDefaultsBag: @unchecked Sendable {
    private let lock = NSLock()
    private var temps: [TemporaryDefaults] = []

    /// 新しい suite を作って覚える。呼ぶたびに別の suite になる。
    func make(_ label: String) -> UserDefaults {
        let temp = TemporaryDefaults(label)
        lock.withLock { temps.append(temp) }
        return temp.defaults
    }

    deinit {
        for temp in temps { temp.remove() }
    }
}
