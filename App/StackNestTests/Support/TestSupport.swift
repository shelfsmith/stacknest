// SPDX-License-Identifier: MIT
// `Sources/StackNestTestSupport`（Wait.swift・TemporaryDefaults.swift）の写し。直すときは両方を直す。
// App の試験は SPM の非 product のターゲットに依存できないので、同じ名前・同じ形でここに置く。
import Foundation

/// `waitUntil` が上限までに条件を満たさなかったときに投げる。何を何秒待ったかを持つ。
struct WaitTimeout: Error, CustomStringConvertible {
    let what: String
    let timeout: Duration

    init(what: String, timeout: Duration) {
        self.what = what
        self.timeout = timeout
    }

    var description: String {
        let label = what.isEmpty ? "condition" : what
        return "Timed out after \(timeout) waiting for \(label)"
    }
}

/// 条件が真になるまでポーリングで待つ。真になったら即座に戻り、上限を超えたら `WaitTimeout` を投げる。
///
/// 呼び出し元の isolation を引き継ぐので、MainActor の試験から MainActor の状態を読む閉包も、
/// nonisolated の試験から actor を await する閉包も渡せる。上限の既定は 30 s で、実時間ではなく
/// 「待ち手に与えた時間」で数える: 1 回眠るごとに実際に眠った時間を引くが、遅れて起きた分は `every` の 2 倍までしか引かない。
/// 全体を並行で回すと協調プールが詰まり、10 ms の眠りからの復帰が数十秒遅れる（G71 の全体の実行で 70 s を実測）。
/// 待たれている仕事も同じ列に並ぶので、列の順番が回ってきた回数で数えれば仕事にも同じだけ順番が回る。
/// 詰まっていなければ実時間とほぼ同じ。成功時は待たない。
func waitUntil(
    _ what: String = "",
    timeout: Duration = .seconds(30),
    every: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () async -> Bool
) async throws {
    try await waitUntil(what, timeout: timeout, every: every, sleep: { try await Task.sleep(for: $0) },
                        isolation: isolation, condition)
}

/// 眠り方を差し替えられる版（試験から上限の数え方を縛るため。internal）。
func waitUntil(
    _ what: String,
    timeout: Duration,
    every: Duration,
    sleep: (Duration) async throws -> Void,
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () async -> Bool
) async throws {
    let clock = ContinuousClock()
    var budget = timeout
    while true {
        if await condition() { return }
        if budget <= .zero { throw WaitTimeout(what: what, timeout: timeout) }
        let before = clock.now
        try await sleep(every)
        // A late wake-up (the waiter could not run) costs at most two ticks of the budget.
        budget -= min(clock.now - before, every * 2)
    }
}

/// 試験用の使い捨ての `UserDefaults`。suite 名は `stacknest-test.<label>.<UUID>` で、別の試験の suite と重ならない。
///
/// `remove()` は領域を消し、`~/Library/Preferences/<suiteName>.plist` も消す。`cfprefsd` が消した plist を
/// 後から書き戻すことは防ぎきれないので（spec §4.5）、残りは試験の後に `Scripts/sweep-test-defaults.sh` が消す。
final class TemporaryDefaults: @unchecked Sendable {
    /// 試験が作る suite の接頭辞。掃除のスクリプトはこの接頭辞の plist だけを消す。
    static let prefix = "stacknest-test."

    let suiteName: String
    let defaults: UserDefaults

    init(_ label: String) {
        let name = "\(Self.prefix)\(label).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else {
            preconditionFailure("UserDefaults(suiteName: \(name)) returned nil")
        }
        self.suiteName = name
        self.defaults = defaults
    }

    /// 領域とその plist を消す。何度呼んでもよい。
    func remove() {
        Self.remove(suiteName: suiteName)
    }

    /// 名前だけを持つ閉包から使う。接頭辞 `stacknest-test.` で始まらない名前は本物の設定を消しうるので止める。
    static func remove(suiteName: String) {
        precondition(suiteName.hasPrefix(prefix) && suiteName.count > prefix.count && !suiteName.contains("/"),
                     "TemporaryDefaults.remove refuses non-test suite \(suiteName)")
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        CFPreferencesAppSynchronize(suiteName as CFString)
        let plist = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
            .appendingPathComponent("\(suiteName).plist", isDirectory: false)
        // Missing file is fine (never written, or already removed).
        try? FileManager.default.removeItem(at: plist)
        CFPreferencesAppSynchronize(suiteName as CFString)
    }
}
