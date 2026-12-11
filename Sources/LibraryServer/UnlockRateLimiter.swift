// SPDX-License-Identifier: MIT
import Foundation

/// #2: ロック庫 unlock のブルートフォース抑止。
///
/// **ライブラリ UUID ＋ principal**ごとに連続失敗回数を数え、`maxFailures` に達したら
/// 締め出しの間 unlock を拒否する（429）。成功でカウンタをリセットする。
///
/// 締め出しの長さは、同じ書庫＋principal で締め出しが繰り返されるたびに倍になる
/// （`lockoutSeconds` から始めて `maxLockoutSeconds` で止まる）。延びは成功か、
/// 失敗の無い `quietResetSeconds` で消える。上限を短めに抑えるのは、ローカルの口では
/// 全員が同じ principal になり、1 つのクライアントの誤りがほかを長く止めないようにするため。
/// プロセス内メモリのみ（Tailscale 前提・サーバ再起動でリセットされる程度の抑止で十分）。
/// `now` は注入可能でテスト容易性を確保する。
///
/// G23 (M3): キーを library 単体から library＋principal へ変更した。
/// 単体だと、閲覧トークンを渡した相手が失敗を繰り返すだけで**正当な所有者を締め出せた**
/// （可用性攻撃）。principal は接続の `libraryPrincipal`（grant の id、固定トークンは鍵ごとの名前）を用い、
/// **トークンの生値は使わない**。
public actor UnlockRateLimiter {
    private struct State {
        var count: Int = 0
        var lockedUntil: Date?
        /// G23 Codex High #2: 検証中（actor 外で PBKDF2 を回している）試行の数。
        /// 失敗が記録される前のゲート通過を数えるために必要。
        var inFlight: Int = 0
        /// これまでに起きた締め出しの回数（次の締め出しの長さを決める）。
        var lockoutLevel: Int = 0
        /// 最後に失敗を記録した（または締め出しが始まった）時刻。
        var lastFailureAt: Date?

        var isIdle: Bool { count == 0 && lockedUntil == nil && inFlight == 0 && lockoutLevel == 0 }
    }
    private struct Key: Hashable { let library: String; let principal: String }
    private var states: [Key: State] = [:]

    public let maxFailures: Int
    /// 最初の締め出しの長さ。
    public let lockoutSeconds: TimeInterval
    /// 締め出しの長さの上限。
    public let maxLockoutSeconds: TimeInterval
    /// 失敗がこの秒数続けて無ければ、延びと失敗の数を消す。
    public let quietResetSeconds: TimeInterval
    /// 同一 principal が同時に検証へ入れる上限。PBKDF2 は意図的に重いので、
    /// 並行数を絞らないとレート制限とは別に CPU 枯渇攻撃が成立する。
    public let maxConcurrentAttempts: Int

    public init(maxFailures: Int = 5, lockoutSeconds: TimeInterval = 30,
                maxLockoutSeconds: TimeInterval = 300, quietResetSeconds: TimeInterval = 3600,
                maxConcurrentAttempts: Int = 2) {
        self.maxFailures = maxFailures
        self.lockoutSeconds = lockoutSeconds
        self.maxLockoutSeconds = max(lockoutSeconds, maxLockoutSeconds)
        self.quietResetSeconds = quietResetSeconds
        self.maxConcurrentAttempts = maxConcurrentAttempts
    }

    /// 試行枠の予約結果。
    public enum AttemptPermit: Equatable, Sendable {
        case granted
        /// ロックアウト中。`retryAfter` 秒後に再挑戦できる。
        case lockedOut(retryAfter: Int)
        /// 同時実行が多すぎる（検証中の試行が上限に達している）。
        case tooManyConcurrent(retryAfter: Int)
    }

    /// G23 Codex High #2: **ゲート判定と枠の確保を actor 内で原子的に行う**。
    ///
    /// 以前は `isLockedOut` → （actor 外で PBKDF2 検証）→ `recordFailure` の 3 段階だったため、
    /// 同一 principal から要求を同時送信すると**すべてが失敗記録前にゲートを通過**した。
    /// 閾値 5 回でも並行 100 要求なら 100 回の検証が走り、レート制限が実質無効になるうえ、
    /// PBKDF2 210,000 回 × 並行数の CPU を消費させられる。
    ///
    /// 予約した側は必ず `finishAttempt(_:principal:success:)` か `releaseAttempt(_:principal:)` を呼ぶこと。
    public func beginAttempt(_ uuid: String, principal: String, now: Date = Date()) -> AttemptPermit {
        sweep(now: now)
        let key = Key(library: uuid, principal: principal)
        var st = normalized(states[key] ?? State(), now: now)
        if let until = st.lockedUntil {
            states[key] = st
            return .lockedOut(retryAfter: max(1, Int(until.timeIntervalSince(now).rounded(.up))))
        }
        // 記録された失敗だけで閾値に達しているときは締め出す。
        if st.count >= maxFailures {
            let length = startLockout(&st, now: now)
            states[key] = st
            return .lockedOut(retryAfter: max(1, Int(length.rounded(.up))))
        }
        // 検証中のものを含めると閾値に達するなら、これ以上は検証へ入れない。
        // 締め出しは始めない（検証中の試行は成功するか、枠を返すだけかもしれない）。
        // 締め出しは `finishAttempt` で記録された失敗からだけ始まる。
        if st.count + st.inFlight >= maxFailures {
            states[key] = st
            return .tooManyConcurrent(retryAfter: 1)
        }
        if st.inFlight >= maxConcurrentAttempts {
            states[key] = st
            return .tooManyConcurrent(retryAfter: 1)
        }
        st.inFlight += 1
        states[key] = st
        return .granted
    }

    /// 予約した試行の後始末。成功ならカウンタと延びを消し、失敗なら加算する。
    public func finishAttempt(_ uuid: String, principal: String, success: Bool, now: Date = Date()) {
        let key = Key(library: uuid, principal: principal)
        guard let current = states[key] else { return }
        var st = normalized(current, now: now)
        st.inFlight = max(0, st.inFlight - 1)
        if success {
            // 成功: この principal のカウンタ／ロック／延びを解除する（in-flight は保持）。
            states[key] = st.inFlight > 0 ? State(inFlight: st.inFlight) : nil
            return
        }
        st.count += 1
        st.lastFailureAt = now
        // 締め出し中に届いた失敗は、新しい締め出しを始めない（1 回の締め出しで 1 段だけ延ばす）。
        if st.count >= maxFailures && st.lockedUntil == nil { startLockout(&st, now: now) }
        states[key] = st
    }

    /// 予約した枠だけを返す（試行として数えない）。失敗の数・締め出し・延びは変えない。
    /// 要求の本文が読めず、照合まで進まなかったときに使う。
    public func releaseAttempt(_ uuid: String, principal: String, now: Date = Date()) {
        let key = Key(library: uuid, principal: principal)
        guard let current = states[key] else { return }
        var st = normalized(current, now: now)
        st.inFlight = max(0, st.inFlight - 1)
        states[key] = st.isIdle ? nil : st
    }

    /// 締め出しを始め、その長さを返す。長さは段ごとに倍にし、上限で止める。
    @discardableResult
    private func startLockout(_ st: inout State, now: Date) -> TimeInterval {
        let factor = pow(2.0, Double(min(st.lockoutLevel, 30)))
        let length = min(lockoutSeconds * factor, maxLockoutSeconds)
        st.lockedUntil = now.addingTimeInterval(length)
        st.lockoutLevel += 1
        st.lastFailureAt = now
        return length
    }

    /// 期限切れの締め出しを解き（数は 0 に戻し、延びは残す）、失敗の無い期間が続いていれば延びも消す。
    private func normalized(_ state: State, now: Date) -> State {
        var st = state
        if let until = st.lockedUntil, now >= until {
            st.lockedUntil = nil
            st.count = 0
        }
        if st.lockedUntil == nil, let last = st.lastFailureAt,
           now.timeIntervalSince(last) >= quietResetSeconds {
            st.count = 0
            st.lockoutLevel = 0
            st.lastFailureAt = nil
        }
        return st
    }

    /// 古くなった状態を掃除する。検証中の試行がある状態は消さない（後始末が届くため）。
    private func sweep(now: Date) {
        for (key, state) in states {
            let st = normalized(state, now: now)
            if st.isIdle { states[key] = nil } else { states[key] = st }
        }
    }
}
