// SPDX-License-Identifier: MIT
import Testing
@testable import StackNestTestSupport

@MainActor
private final class MainActorFlag {
    var calls = 0
}

private actor Counter {
    var value = 0
    func bump() -> Int { value += 1; return value }
}

@Suite("G71: waitUntil")
struct WaitTests {
    @Test func waitUntilReturnsAsSoonAsTrue() async throws {
        var calls = 0
        try await waitUntil("third call") {
            calls += 1
            return calls >= 3
        }
        #expect(calls == 3)
    }

    @Test func waitUntilThrowsWaitTimeoutWhenNeverTrue() async {
        do {
            try await waitUntil("the impossible", timeout: .milliseconds(50)) { false }
            Issue.record("expected WaitTimeout")
        } catch let error as WaitTimeout {
            #expect(error.description.contains("the impossible"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    // The limit counts the time the waiter was given, not the time it could not run: a waiter whose wake-ups
    // come late (a crowded cooperative pool) must not time out early. Each 10 ms sleep takes 100 ms here.
    @Test func waitUntilDoesNotCountLateWakeUpsAgainstTheLimit() async throws {
        var calls = 0
        var sleeps = 0
        try await waitUntil("third call", timeout: .milliseconds(50), every: .milliseconds(10),
                            sleep: { _ in
                                sleeps += 1
                                try await Task.sleep(for: .milliseconds(100))
                            }) {
            calls += 1
            return calls >= 3
        }
        #expect(calls == 3)
        #expect(sleeps == 2)
    }

    // The closure reads MainActor-isolated state from a MainActor test.
    @MainActor @Test func waitUntilWorksFromMainActorWithMainActorState() async throws {
        let flag = MainActorFlag()
        try await waitUntil("main actor flag") {
            flag.calls += 1
            return flag.calls >= 2
        }
        #expect(flag.calls == 2)
    }

    // The closure awaits an actor from a nonisolated test.
    @Test func waitUntilWorksFromNonisolatedAwaitingAnActor() async throws {
        let counter = Counter()
        try await waitUntil("actor counter") {
            await counter.bump() >= 2
        }
        #expect(await counter.value == 2)
    }
}
