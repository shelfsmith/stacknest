// SPDX-License-Identifier: MIT

/// `waitUntil` が上限までに条件を満たさなかったときに投げる。何を何秒待ったかを持つ。
public struct WaitTimeout: Error, CustomStringConvertible {
    public let what: String
    public let timeout: Duration

    public init(what: String, timeout: Duration) {
        self.what = what
        self.timeout = timeout
    }

    public var description: String {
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
public func waitUntil(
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
