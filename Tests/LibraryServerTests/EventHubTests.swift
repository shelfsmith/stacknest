// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import LibraryServer
import LibraryServerAPI

@Suite("EventHub")
struct EventHubTests {
    @Test func publishReachesInScopeSubscriberOnly() async throws {
        let hub = EventHub()
        let a = await hub.subscribe(scope: .all)
        let b = await hub.subscribe(scope: .libraries(["other"]))   // "u1" を含まない scope
        await hub.publish(.bookChanged(library: "u1", bookID: 7))
        // a（.all）は受信
        var itA = a.stream.makeAsyncIterator()
        #expect(await itA.next() == .bookChanged(library: "u1", bookID: 7))
        // b（scope 外）へは届かない → unsubscribe で finish させ nil を確認
        await hub.unsubscribe(b.id)
        var itB = b.stream.makeAsyncIterator()
        #expect(await itB.next() == nil)
    }

    @Test func unsubscribeStopsDelivery() async throws {
        let hub = EventHub()
        let s = await hub.subscribe(scope: .all)
        await hub.unsubscribe(s.id)
        await hub.publish(.structureChanged(library: "u1"))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == nil)   // 解除後は finish 済みで nil
    }

    // MARK: - G23 (#15): 施錠庫のイベント粒度

    /// 施錠庫の bookChanged は bookID を落として structureChanged に丸める。
    /// bookID は連番のため、そのまま流すと未解錠のクライアントに蔵書数の概算が漏れる。
    @Test func lockedLibraryBookChangedIsCoarsened() async throws {
        let hub = EventHub(isLibraryLocked: { $0 == "locked" })
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.bookChanged(library: "locked", bookID: 42))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .structureChanged(library: "locked"))
        await hub.unsubscribe(s.id)
    }

    /// 非施錠庫は従来どおり bookID を保つ（ライブ同期の粒度を落とさない）。
    @Test func unlockedLibraryKeepsBookID() async throws {
        let hub = EventHub(isLibraryLocked: { _ in false })
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.bookChanged(library: "open", bookID: 7))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .bookChanged(library: "open", bookID: 7))
        await hub.unsubscribe(s.id)
    }

    /// 施錠庫でも structureChanged 等はそのまま流す（変更の事実は既に GET /libraries で公開されている）。
    @Test func lockedLibraryStillDeliversNonBookEvents() async throws {
        let hub = EventHub(isLibraryLocked: { _ in true })
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.settingsChanged(library: "locked"))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .settingsChanged(library: "locked"))
        await hub.unsubscribe(s.id)
    }

    /// scope 外へは施錠の有無にかかわらず届かない（既存のフィルタを壊していない）。
    @Test func scopeStillFiltersForLockedLibraries() async throws {
        let hub = EventHub(isLibraryLocked: { _ in true })
        let s = await hub.subscribe(scope: .libraries(["other"]))
        await hub.publish(.bookChanged(library: "locked", bookID: 1))
        await hub.unsubscribe(s.id)
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == nil)
    }

    // MARK: - G62b: 配信していない書庫のイベントは送らない

    /// 書庫に紐づくイベントは種類を問わず、`.unserved` の書庫の分は scope `.all` にも届かない。
    @Test func unservedLibraryEventsOfEveryKindAreDropped() async throws {
        let hub = EventHub(libraryState: { $0 == "served" ? .unlocked : .unserved })
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.bookChanged(library: "hidden", bookID: 1))
        await hub.publish(.structureChanged(library: "hidden"))
        await hub.publish(.settingsChanged(library: "hidden"))
        await hub.publish(.maintenanceProgress(library: "hidden", job: "full-scan", done: 1, total: 2))
        await hub.publish(.maintenanceFinished(library: "hidden", job: "full-scan", outcome: "done", count: 2))
        await hub.publish(.bookChanged(library: "served", bookID: 9))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .bookChanged(library: "served", bookID: 9))
        await hub.unsubscribe(s.id)
    }

    /// 新しい形の `.locked` も G23 と同じに丸める。
    @Test func lockedStateCoarsensLikeBefore() async throws {
        let hub = EventHub(libraryState: { _ in .locked })
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.bookChanged(library: "locked", bookID: 42))
        await hub.publish(.settingsChanged(library: "locked"))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .structureChanged(library: "locked"))
        #expect(await it.next() == .settingsChanged(library: "locked"))
        await hub.unsubscribe(s.id)
    }

    // MARK: - Maintenance numbers of locked libraries

    /// By default the numbers of maintenance events for a locked library are 0; the kind still flows.
    @Test func lockedMaintenanceNumbersAreZeroedByDefault() async throws {
        let hub = EventHub(libraryState: { _ in .locked })
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.maintenanceProgress(library: "locked", job: "full-scan", done: 3, total: 8))
        await hub.publish(.maintenanceFinished(library: "locked", job: "full-scan", outcome: "done", count: 8))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .maintenanceProgress(library: "locked", job: "full-scan", done: 0, total: 0))
        #expect(await it.next() == .maintenanceFinished(library: "locked", job: "full-scan", outcome: "done", count: 0))
        await hub.unsubscribe(s.id)
    }

    /// A hub that does not hide counts keeps the numbers (bookChanged is still coarsened).
    @Test func hubWithoutHidingKeepsLockedMaintenanceNumbers() async throws {
        let hub = EventHub(libraryState: { _ in .locked }, hidesLockedCounts: false)
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.maintenanceProgress(library: "locked", job: "full-scan", done: 3, total: 8))
        await hub.publish(.bookChanged(library: "locked", bookID: 5))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .maintenanceProgress(library: "locked", job: "full-scan", done: 3, total: 8))
        #expect(await it.next() == .structureChanged(library: "locked"))
        await hub.unsubscribe(s.id)
    }

    /// Unlocked libraries keep the numbers.
    @Test func unlockedMaintenanceNumbersStay() async throws {
        let hub = EventHub(libraryState: { _ in .unlocked })
        let s = await hub.subscribe(scope: .all)
        await hub.publish(.maintenanceFinished(library: "open", job: "full-scan", outcome: "done", count: 8))
        var it = s.stream.makeAsyncIterator()
        #expect(await it.next() == .maintenanceFinished(library: "open", job: "full-scan", outcome: "done", count: 8))
        await hub.unsubscribe(s.id)
    }

    // MARK: - 数と送り待ちの上限

    private func hub(streams: Int, buffer: Int = RequestLimits().eventBuffer) -> EventHub {
        var limits = RequestLimits()
        limits.eventBuffer = buffer
        limits.eventStreamsPerPrincipal = streams
        return EventHub(limits: limits)
    }

    @Test func refusesStreamsBeyondTheLimitOfThePrincipal() async throws {
        let hub = hub(streams: 2)
        let first = try #require(await hub.subscribe(scope: .all, principal: "a"))
        let second = try #require(await hub.subscribe(scope: .all, principal: "a"))
        #expect(await hub.subscribe(scope: .all, principal: "a") == nil)
        let other = await hub.subscribe(scope: .all, principal: "b")
        #expect(other != nil)
        // Ending one stream twice frees one place, not two.
        await hub.unsubscribe(first.id)
        await hub.unsubscribe(first.id)
        let third = await hub.subscribe(scope: .all, principal: "a")
        #expect(third != nil)
        #expect(await hub.subscribe(scope: .all, principal: "a") == nil)
        withExtendedLifetime(second) {}
    }

    /// まとめて編集した分の通知は、読み手が走り出す前に全部出ても届き、流れも終わらない。
    @Test func burstOfEditsKeepsTheStream() async throws {
        let hub = EventHub()
        let stream = try #require(await hub.subscribe(scope: .all, principal: "a"))
        let events = (1...100).map { LiveEvent.bookChanged(library: "u1", bookID: $0) }
        for event in events { await hub.publish(event) }
        await hub.publish(.settingsChanged(library: "u1"))
        await hub.unsubscribe(stream.id)
        var received: [LiveEvent] = []
        for await event in stream.stream { received.append(event) }
        #expect(received == events + [.settingsChanged(library: "u1")])
    }

    /// 送り待ちが満ちるまでは全部届き、あふれたら、その購読だけが終わって数が戻る。
    @Test func overflowEndsTheStream() async throws {
        let buffer = 8
        let hub = hub(streams: 1, buffer: buffer)
        let events: [LiveEvent] = (0..<buffer).map { id in
            switch id % 3 {
            case 0: .bookChanged(library: "u\(id % 2)", bookID: id)
            case 1: .settingsChanged(library: "u\(id % 2)")
            default: .maintenanceProgress(library: "u\(id % 2)", job: "full-scan", done: id, total: buffer)
            }
        }
        let slow = try #require(await hub.subscribe(scope: .all, principal: "slow"))
        let other = try #require(await hub.subscribe(scope: .all, principal: "other"))
        var reader = other.stream.makeAsyncIterator()
        for event in events {
            await hub.publish(event)
            #expect(await reader.next() == event)
        }
        // A full buffer is not an overflow yet.
        #expect(await hub.subscribe(scope: .all, principal: "slow") == nil)

        await hub.publish(.structureChanged(library: "u1"))
        #expect(await reader.next() == .structureChanged(library: "u1"))
        let again = await hub.subscribe(scope: .all, principal: "slow")
        #expect(again != nil)
        // Without the end this loop would never return, so end the stream here at the latest.
        await hub.unsubscribe(slow.id)
        var received: [LiveEvent] = []
        for await event in slow.stream { received.append(event) }
        #expect(received == events)

        await hub.publish(.settingsChanged(library: "u0"))
        #expect(await reader.next() == .settingsChanged(library: "u0"))
        #expect(await hub.subscribe(scope: .all, principal: "other") == nil)
    }
}
