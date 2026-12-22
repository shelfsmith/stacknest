// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import LibraryServer

/// 重い処理の順番待ち。時刻は手動で進め、実時間では待たない。
@Suite("Fair work gate", .timeLimit(.minutes(1)))
struct FairWorkGateTests {
    private let later = ContinuousClock.now.advanced(by: .seconds(3600))

    /// 名前の付いた要求を 1 本起こす。body は `board.finish(name)` まで枠を握る。
    private func start(_ name: String, principal: String, lane: String = "L",
                       gate: FairWorkGate, board: Board) -> Task<String, any Error> {
        let deadline = later
        return Task {
            try await gate.withSlot(lane: lane, principal: principal, deadline: deadline) {
                await board.run(name)
                return name
            }
        }
    }

    private func waitForWaiters(_ count: Int, lane: String = "L", gate: FairWorkGate) async throws {
        try await eventually("\(count) waiting") { await gate.waitingCount(lane: lane) == count }
    }

    /// 枠も記録も残っていないこと。
    private func expectIdle(_ gate: FairWorkGate) async throws {
        try await eventually("gate is idle") { await gate.lanes.isEmpty }
    }

    @Test func runsOneAtATimePerLane() async throws {
        let gate = FairWorkGate(limitPerLane: 1, maxWaitingPerPrincipal: 16)
        let board = Board()
        let first = start("first", principal: "a", gate: gate, board: board)
        try await board.waitForStarts(1)
        let second = start("second", principal: "b", gate: gate, board: board)
        try await waitForWaiters(1, gate: gate)
        let other = start("other", principal: "a", lane: "M", gate: gate, board: board)
        try await board.waitForStarts(2)
        #expect(await board.started == ["first", "other"])

        await board.finish("first")
        try await board.waitForStarts(3)
        #expect(await board.started == ["first", "other", "second"])
        await board.finish("second")
        await board.finish("other")
        #expect(try await first.value == "first")
        #expect(try await second.value == "second")
        #expect(try await other.value == "other")
        try await expectIdle(gate)
    }

    /// 1 本目を走らせたまま残りを順に並べ、1 本ずつ終わらせたときの始まる順を返す。
    private func startOrder(_ requests: [(name: String, principal: String)]) async throws -> [String] {
        let gate = FairWorkGate(limitPerLane: 1, maxWaitingPerPrincipal: 16)
        let board = Board()
        var tasks: [Task<String, any Error>] = []
        for (index, request) in requests.enumerated() {
            tasks.append(start(request.name, principal: request.principal, gate: gate, board: board))
            if index == 0 {
                try await board.waitForStarts(1)
            } else {
                try await waitForWaiters(index, gate: gate)
            }
        }
        for count in 1...requests.count {
            try await board.waitForStarts(count)
            let started = await board.started
            #expect(started.count == count)
            await board.finish(started[count - 1])
        }
        for task in tasks { _ = try await task.value }
        try await expectIdle(gate)
        return await board.started
    }

    @Test func alternatesBetweenPrincipals() async throws {
        let order = try await startOrder([("a1", "a"), ("a2", "a"), ("a3", "a"), ("b1", "b")])
        #expect(order == ["a1", "a2", "b1", "a3"])
    }

    @Test func keepsOrderWithinAPrincipal() async throws {
        let order = try await startOrder([("a1", "a"), ("a2", "a"), ("a3", "a"), ("a4", "a"), ("a5", "a")])
        #expect(order == ["a1", "a2", "a3", "a4", "a5"])
    }

    @Test func refusesTheSeventeenthWaiter() async throws {
        let gate = FairWorkGate(limitPerLane: 1, maxWaitingPerPrincipal: 16)
        let board = Board()
        var tasks = [start("running", principal: "a", gate: gate, board: board)]
        try await board.waitForStarts(1)
        for index in 1...16 {
            tasks.append(start("a\(index)", principal: "a", gate: gate, board: board))
            try await waitForWaiters(index, gate: gate)
        }
        await #expect(throws: WorkGateBusy.self) {
            try await gate.withSlot(lane: "L", principal: "a", deadline: later) {}
        }
        #expect(await gate.waitingCount(lane: "L") == 16)

        tasks.append(start("b1", principal: "b", gate: gate, board: board))
        try await waitForWaiters(17, gate: gate)

        await board.finishEverything()
        for task in tasks { _ = try await task.value }
        #expect(await board.started.count == 18)
        try await expectIdle(gate)
    }

    @Test func refusesAtTheDeadline() async throws {
        let sleeper = ManualSleeper()
        let gate = FairWorkGate(limitPerLane: 1, maxWaitingPerPrincipal: 16, sleepUntil: { try await sleeper.sleep(until: $0) })
        let board = Board()
        let running = start("running", principal: "a", gate: gate, board: board)
        try await board.waitForStarts(1)
        let late = start("late", principal: "a", gate: gate, board: board)
        try await eventually("timer is armed") { await sleeper.deadlines == [later] }

        await sleeper.wakeAll()
        await #expect(throws: WorkGateBusy.self) { try await late.value }
        #expect(await gate.waitingCount(lane: "L") == 0)

        let next = start("next", principal: "a", gate: gate, board: board)
        try await waitForWaiters(1, gate: gate)
        await board.finish("running")
        try await board.waitForStarts(2)
        await board.finish("next")
        _ = try await running.value
        _ = try await next.value
        #expect(await board.started == ["running", "next"])
        try await expectIdle(gate)
        // 始まった要求のタイマーは残さない
        try await eventually("timers are cancelled") { await sleeper.deadlines.isEmpty }
    }

    @Test func startsAtOnceEvenPastTheDeadline() async throws {
        let gate = FairWorkGate(limitPerLane: 1, maxWaitingPerPrincipal: 16)
        let past = ContinuousClock.now.advanced(by: .seconds(-60))
        let value = try await gate.withSlot(lane: "L", principal: "a", deadline: past) { 42 }
        #expect(value == 42)
        try await expectIdle(gate)
    }

    @Test func releasesOnErrorAndCancellation() async throws {
        struct Failure: Error {}
        let gate = FairWorkGate(limitPerLane: 1, maxWaitingPerPrincipal: 16)
        let board = Board()
        let deadline = later

        // body が投げる
        let failing = Task {
            try await gate.withSlot(lane: "L", principal: "a", deadline: deadline) {
                await board.run("failing")
                throw Failure()
            }
        }
        try await board.waitForStarts(1)
        let afterFailure = start("afterFailure", principal: "a", gate: gate, board: board)
        try await waitForWaiters(1, gate: gate)
        await board.finish("failing")
        await #expect(throws: Failure.self) { try await failing.value }
        try await board.waitForStarts(2)

        // 待ちの Task を取り消す
        let abandoned = start("abandoned", principal: "a", gate: gate, board: board)
        try await waitForWaiters(1, gate: gate)
        let afterAbandoned = start("afterAbandoned", principal: "a", gate: gate, board: board)
        try await waitForWaiters(2, gate: gate)
        abandoned.cancel()
        await #expect(throws: CancellationError.self) { try await abandoned.value }
        #expect(await gate.waitingCount(lane: "L") == 1)
        await board.finish("afterFailure")
        _ = try await afterFailure.value
        try await board.waitForStarts(3)
        await board.finish("afterAbandoned")
        _ = try await afterAbandoned.value

        // 実行中の Task を取り消す
        let cancelled = Task {
            try await gate.withSlot(lane: "L", principal: "a", deadline: deadline) {
                await board.note("cancelled")
                try await Task.sleep(for: .seconds(3600))
            }
        }
        try await board.waitForStarts(4)
        let last = start("last", principal: "b", gate: gate, board: board)
        try await waitForWaiters(1, gate: gate)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try await board.waitForStarts(5)
        await board.finish("last")
        _ = try await last.value

        #expect(await board.started == ["failing", "afterFailure", "afterAbandoned", "cancelled", "last"])
        try await expectIdle(gate)
    }

    @Test func grantAndTimeoutRaceResumesOnce() async throws {
        for round in 0..<200 {
            let sleeper = ManualSleeper()
            let gate = FairWorkGate(limitPerLane: 1, maxWaitingPerPrincipal: 16, sleepUntil: { try await sleeper.sleep(until: $0) })
            let board = Board()
            let running = start("running", principal: "a", gate: gate, board: board)
            try await board.waitForStarts(1)
            await board.finish("contender") // 始まったらすぐ終わる
            let contender = start("contender", principal: "b", gate: gate, board: board)
            try await eventually("timer is armed") { await sleeper.deadlines.count == 1 }

            // 先に起こす側を交互に替える
            if round.isMultiple(of: 2) {
                async let grant: Void = board.finish("running")
                async let timeout: Void = sleeper.wakeAll()
                _ = await (grant, timeout)
            } else {
                async let timeout: Void = sleeper.wakeAll()
                async let grant: Void = board.finish("running")
                _ = await (grant, timeout)
            }
            _ = try await running.value

            let ran: Bool
            switch await contender.result {
            case .success: ran = true
            case .failure(let error):
                #expect(error is WorkGateBusy)
                ran = false
            }
            #expect(await board.started == (ran ? ["running", "contender"] : ["running"]))
            try await expectIdle(gate)
            #expect(try await gate.withSlot(lane: "L", principal: "c", deadline: later) { true })
        }
    }
}

// MARK: - 試験の道具

private struct NeverHappened: Error, CustomStringConvertible {
    let description: String
}

/// 条件が成り立つまで順番を譲る。成り立たなければ固まらずに失敗する。
private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
    for _ in 0..<200_000 {
        if await condition() { return }
        await Task.yield()
    }
    throw NeverHappened(description: "never happened: \(what)")
}

/// 始まった順を記録し、`finish` されるまで body を止めておく。
private actor Board {
    private(set) var started: [String] = []
    private var held: [String: CheckedContinuation<Void, Never>] = [:]
    private var finished: Set<String> = []
    private var finishesEverything = false

    func note(_ name: String) { started.append(name) }

    func run(_ name: String) async {
        started.append(name)
        if finishesEverything || finished.contains(name) { return }
        await withCheckedContinuation { held[name] = $0 }
    }

    func finish(_ name: String) {
        finished.insert(name)
        held.removeValue(forKey: name)?.resume()
    }

    func finishEverything() {
        finishesEverything = true
        for continuation in held.values { continuation.resume() }
        held = [:]
    }

    nonisolated func waitForStarts(_ count: Int) async throws {
        try await eventually("\(count) started") { await started.count >= count }
    }
}

/// `wakeAll` まで返らない `sleepUntil`。取り消されたら投げて抜ける。
private actor ManualSleeper {
    private var sleepers: [UUID: (deadline: ContinuousClock.Instant, continuation: CheckedContinuation<Void, any Error>)] = [:]
    var deadlines: [ContinuousClock.Instant] { sleepers.values.map(\.deadline) }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepers[id] = (deadline, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func wakeAll() {
        for sleeper in sleepers.values { sleeper.continuation.resume() }
        sleepers = [:]
    }

    private func cancel(_ id: UUID) {
        sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}
