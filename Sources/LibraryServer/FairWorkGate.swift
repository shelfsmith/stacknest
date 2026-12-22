// SPDX-License-Identifier: MIT
import Foundation

/// 待ちの数か待ち時間が上限に達し、処理を始めずに断った。
struct WorkGateBusy: Error {}

/// 重い処理の順番待ち。列（lane）ごとに同時の数を抑え、空いた枠は待ちのある主体へ交代で渡す。
/// 同じ主体の中は先着順。待つ間はスレッドをふさがない。
actor FairWorkGate {
    struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
        let timer: Task<Void, Never>
    }

    /// 待ちがあるのは枠が埋まっているときだけ（空いた枠は、数を減らさず次の待ちへ直接渡す）。
    struct Lane {
        var running = 0
        /// 待ちのある主体だけを持つ（空の配列は残さない）。
        var waiting: [String: [Waiter]] = [:]
        /// 次に枠を渡す順。`waiting` のキーと同じ主体が 1 回ずつ並ぶ。
        var turns: [String] = []
    }

    private let limitPerLane: Int
    private let maxWaitingPerPrincipal: Int
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void
    /// 使われている列だけを持つ。
    private(set) var lanes: [String: Lane] = [:]

    init(limitPerLane: Int, maxWaitingPerPrincipal: Int,
         sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void
            = { try await Task.sleep(until: $0, clock: .continuous) }) {
        precondition(limitPerLane > 0, "a lane needs at least one slot")
        self.limitPerLane = limitPerLane
        self.maxWaitingPerPrincipal = maxWaitingPerPrincipal
        self.sleepUntil = sleepUntil
    }

    /// 枠を取って `body` を actor の外で走らせ、成功・エラー・取り消しのどれでも枠を返す。
    /// 枠が空いていれば `deadline` を過ぎていてもすぐ始める。始められなければ `WorkGateBusy`、
    /// 待つ間に取り消されたら `CancellationError` を投げる。
    nonisolated func withSlot<T: Sendable>(lane: String, principal: String, deadline: ContinuousClock.Instant,
                                           _ body: () async throws -> T) async throws -> T {
        try await acquire(lane: lane, principal: principal, deadline: deadline)
        // ここから release までの間に、body のほかに投げるものを置かない（枠が戻らなくなる）
        do {
            let value = try await body()
            await release(lane: lane)
            return value
        } catch {
            await release(lane: lane)
            throw error
        }
    }

    func waitingCount(lane: String) -> Int {
        lanes[lane]?.waiting.values.reduce(0) { $0 + $1.count } ?? 0
    }

    // MARK: - 枠の受け渡し

    private func acquire(lane: String, principal: String, deadline: ContinuousClock.Instant) async throws {
        let state = lanes[lane, default: Lane()]
        if state.running < limitPerLane {
            lanes[lane, default: Lane()].running += 1
            return
        }
        guard state.waiting[principal, default: []].count < maxWaitingPerPrincipal else { throw WorkGateBusy() }

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                enqueue(id: id, continuation: continuation, lane: lane, principal: principal, deadline: deadline)
            }
        } onCancel: {
            Task { await self.abandon(id: id, lane: lane, principal: principal, error: CancellationError()) }
        }
    }

    private func enqueue(id: UUID, continuation: CheckedContinuation<Void, any Error>,
                         lane: String, principal: String, deadline: ContinuousClock.Instant) {
        let timer = Task { [sleepUntil] in
            // 枠を渡した後の cancel で抜けたときは、待ちがもう無いので abandon は何もしない
            try? await sleepUntil(deadline)
            self.abandon(id: id, lane: lane, principal: principal, error: WorkGateBusy())
        }
        let waiter = Waiter(id: id, continuation: continuation, timer: timer)
        if lanes[lane]?.waiting[principal] == nil { lanes[lane]?.turns.append(principal) }
        lanes[lane]?.waiting[principal, default: []].append(waiter)
    }

    /// 待ちを列から外して断る。すでに枠を渡した・外した待ちなら何もしない（再開は外した側だけが行う）。
    private func abandon(id: UUID, lane: String, principal: String, error: any Error) {
        guard let index = lanes[lane]?.waiting[principal]?.firstIndex(where: { $0.id == id }),
              let waiter = lanes[lane]?.waiting[principal]?.remove(at: index) else { return }
        if lanes[lane]?.waiting[principal]?.isEmpty == true {
            lanes[lane]?.waiting[principal] = nil
            lanes[lane]?.turns.removeAll { $0 == principal }
        }
        waiter.timer.cancel()
        waiter.continuation.resume(throwing: error)
    }

    private func release(lane: String) {
        guard var state = lanes[lane] else { return }
        guard !state.turns.isEmpty else {
            state.running -= 1
            lanes[lane] = state.running == 0 ? nil : state
            return
        }
        let principal = state.turns.removeFirst()
        var queue = state.waiting.removeValue(forKey: principal) ?? []
        let next = queue.removeFirst()
        if !queue.isEmpty {
            state.waiting[principal] = queue
            state.turns.append(principal)
        }
        lanes[lane] = state
        next.timer.cancel()
        next.continuation.resume()
    }
}
