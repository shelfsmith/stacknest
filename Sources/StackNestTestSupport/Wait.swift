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
/// nonisolated の試験から actor を await する閉包も渡せる。上限の既定は 30 s
/// （全体を並行で回して MainActor が混んでも落ちないように。成功時は待たない）。
public func waitUntil(
    _ what: String = "",
    timeout: Duration = .seconds(30),
    every: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while true {
        if await condition() { return }
        if clock.now >= deadline { throw WaitTimeout(what: what, timeout: timeout) }
        try await Task.sleep(for: every)
    }
}
