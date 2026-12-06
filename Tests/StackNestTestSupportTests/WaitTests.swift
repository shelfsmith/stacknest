// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport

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
        let start = ContinuousClock.now
        try await waitUntil("third call") {
            calls += 1
            return calls >= 3
        }
        #expect(calls == 3)
        #expect(ContinuousClock.now - start < .seconds(1))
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
