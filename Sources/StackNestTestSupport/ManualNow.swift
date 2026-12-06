// SPDX-License-Identifier: MIT

import Synchronization

/// 試験で手で進める時計。`ContinuousClock.now` から始まり、`advance(by:)` で進めた分だけ進む。
/// 鍵の保管（`LibraryTokenStore`・`SessionTokenStore`）の `now:` に `{ now() }` として渡し、
/// 実時間を待たずに TTL の境の前後を確かめるのに使う。
public final class ManualNow: Sendable {
    private let current: Mutex<ContinuousClock.Instant>

    public init() {
        current = Mutex(ContinuousClock.now)
    }

    /// 今の時刻を返す。
    public func callAsFunction() -> ContinuousClock.Instant {
        current.withLock { $0 }
    }

    /// 時刻を `duration` だけ進める。
    public func advance(by duration: Duration) {
        current.withLock { $0 += duration }
    }
}
