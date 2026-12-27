// SPDX-License-Identifier: MIT
import Testing
import Foundation
import StackNestTestSupport
@testable import AppCore

@Suite("起動時の復元の途中か")
@MainActor
struct StartupRestoreTrackerTests {
    private let clock = ManualNow()
    private let a = URL(fileURLWithPath: "/lib/A.stacknest")
    private let b = URL(fileURLWithPath: "/lib/B.stacknest")

    private func makeTracker() -> StartupRestoreTracker {
        let clock = clock
        return StartupRestoreTracker(now: { clock() })
    }

    @Test func notRestoringBeforeBegin() {
        let t = makeTracker()
        #expect(!t.isRestoring)
        t.expect([a])
        #expect(!t.isRestoring)
    }

    @Test func restoringAfterBegin() {
        let t = makeTracker()
        t.begin()
        #expect(t.isRestoring)
    }

    @Test func nothingToRestoreEndsAtOnce() {
        let t = makeTracker()
        t.begin()
        t.expect([])
        #expect(!t.isRestoring)
    }

    @Test func endsWhenEveryExpectedLibrarySettles() {
        let t = makeTracker()
        t.begin()
        t.expect([a, b])
        #expect(t.isRestoring)
        t.settled(a)
        #expect(t.isRestoring)
        t.settled(a)   // 同じライブラリの 2 回目は数えない
        #expect(t.isRestoring)
        t.settled(b)
        #expect(!t.isRestoring)
    }

    @Test func unexpectedLibraryIsIgnored() {
        let t = makeTracker()
        t.begin()
        t.expect([a])
        t.settled(b)
        #expect(t.isRestoring)
    }

    /// OS が窓を先に復元すると、予定を伝える前に開き終わることがある。その分は待たない。
    @Test func libraryOpenedBeforeItWasExpectedIsNotAwaited() {
        let t = makeTracker()
        t.begin()
        t.settled(a)
        #expect(t.isRestoring)
        t.expect([a, b])
        #expect(t.isRestoring)
        t.settled(b)
        #expect(!t.isRestoring)
    }

    /// 窓の復元が、起動の始まりの知らせより先に終わることもある。
    @Test func libraryOpenedBeforeBeginIsNotAwaited() {
        let t = makeTracker()
        t.settled(a)
        #expect(!t.isRestoring)
        t.begin()
        #expect(t.isRestoring)
        t.expect([a])
        #expect(!t.isRestoring)
    }

    /// 終わった後に開いたライブラリは覚えない（次の `begin`・`expect` で、開き終わった扱いにならない）。
    @Test(arguments: [true, false])
    func settlingAfterTheEndChangesNothing(endsByLimit: Bool) {
        let t = makeTracker()
        t.begin()
        t.expect(endsByLimit ? [a] : [])
        if endsByLimit { clock.advance(by: .seconds(20)) }
        #expect(!t.isRestoring)
        t.settled(b)
        #expect(!t.isRestoring)
        t.begin()
        t.expect([b])
        #expect(t.isRestoring)
    }

    @Test(arguments: [true, false])
    func endsAfterTheLimit(expects: Bool) {
        let t = makeTracker()
        t.begin()
        if expects { t.expect([a]) }
        clock.advance(by: .milliseconds(19_999))
        #expect(t.isRestoring)
        clock.advance(by: .milliseconds(1))
        #expect(!t.isRestoring)
    }

    @Test(arguments: ["/lib/A.stacknest/", "/lib/./A.stacknest", "/lib/x/../A.stacknest"])
    func differentSpellingsOfTheSamePathMatch(path: String) throws {
        let t = makeTracker()
        let other = try #require(URL(string: "file://" + path))
        t.begin()
        t.expect([other])
        #expect(t.isRestoring)
        t.settled(a)
        #expect(!t.isRestoring)
    }
}
