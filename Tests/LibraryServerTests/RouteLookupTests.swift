// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Synchronization
@testable import LibraryServer

/// 相手へ返す経路のインターフェースを引く（`RouteLookup`）と、その結果を覚える（`RouteInterfaceCache`）。
@Suite("Reply route lookup")
struct RouteLookupTests {

    private static let loopbackV4: [UInt8] = [127, 0, 0, 1]
    private static let loopbackV6: [UInt8] = Array(repeating: 0, count: 15) + [1]
    private static let peer: [UInt8] = [100, 64, 0, 1]

    // MARK: - 本物の経路表

    #if canImport(Darwin)
    @Test func loopbackRoutesUseLo0() {
        #expect(RouteLookup.outgoingInterface(forAddressBytes: Self.loopbackV4) == "lo0")
        #expect(RouteLookup.outgoingInterface(forAddressBytes: Self.loopbackV6) == "lo0")
    }

    /// 同時に引いても、それぞれ自分の問い合わせの返事を読む。
    @Test func concurrentLookupsReadTheirOwnReplies() async {
        let results = await withTaskGroup(of: (Int, String?).self) { group in
            for i in 0..<8 {
                group.addTask {
                    let bytes = i.isMultiple(of: 2) ? Self.loopbackV4 : Self.loopbackV6
                    return (i, RouteLookup.outgoingInterface(forAddressBytes: bytes))
                }
            }
            var all: [(Int, String?)] = []
            for await item in group { all.append(item) }
            return all
        }
        #expect(results.count == 8)
        for (i, name) in results { #expect(name == "lo0", "task \(i)") }
    }
    #endif

    @Test(arguments: [[UInt8](), [127, 0, 0], [UInt8](repeating: 0, count: 5), [UInt8](repeating: 1, count: 17)])
    func addressesOfOtherLengthsAreNotLookedUp(_ bytes: [UInt8]) {
        #expect(RouteLookup.outgoingInterface(forAddressBytes: bytes) == nil)
    }

    // MARK: - 覚える

    private final class Fake: Sendable {
        let answers: Mutex<[String?]>
        let calls = Mutex(0)
        let clock = Mutex(ContinuousClock.now)
        init(_ answers: [String?]) { self.answers = Mutex(answers) }

        func lookup(_ bytes: [UInt8]) -> String? {
            calls.withLock { $0 += 1 }
            return answers.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        func advance(_ d: Duration) { clock.withLock { $0 = $0.advanced(by: d) } }
        func cache() -> RouteInterfaceCache {
            RouteInterfaceCache(now: { self.clock.withLock { $0 } }, lookup: { self.lookup($0) })
        }
    }

    /// 通した結果は 5 秒のあいだ引かずに返す。5 秒を過ぎたら引き直す。
    @Test func rememberedRouteIsReusedForFiveSeconds() {
        let fake = Fake(["utun4", "utun4"])
        let cache = fake.cache()
        #expect(cache.interface(for: Self.peer) == "utun4")
        cache.remember("utun4", for: Self.peer)
        fake.advance(.milliseconds(4900))
        #expect(cache.interface(for: Self.peer) == "utun4")
        #expect(fake.calls.withLock { $0 } == 1)
        fake.advance(.milliseconds(200))
        #expect(cache.interface(for: Self.peer) == "utun4")
        #expect(fake.calls.withLock { $0 } == 2)
    }

    /// 覚えるのは `remember` で渡したものだけ（引いただけの結果は覚えない）。アドレスごとに分ける。
    @Test func lookupsAloneAreNotRemembered() {
        let fake = Fake(["en0", "en0", "utun4"])
        let cache = fake.cache()
        #expect(cache.interface(for: Self.peer) == "en0")
        #expect(cache.interface(for: Self.peer) == "en0")
        #expect(fake.calls.withLock { $0 } == 2)
        cache.remember("utun4", for: [100, 64, 0, 2])
        #expect(cache.interface(for: Self.peer) == "utun4")
        #expect(fake.calls.withLock { $0 } == 3)
    }

    /// 引けなければ 1 回だけ引き直す。nil は覚えない。
    @Test func nilIsRetriedOnceAndNotRemembered() {
        let fake = Fake([nil, "utun4"])
        let cache = fake.cache()
        #expect(cache.interface(for: Self.peer) == "utun4")
        #expect(fake.calls.withLock { $0 } == 2)

        let failing = Fake([nil, nil, nil, nil])
        let c2 = failing.cache()
        #expect(c2.interface(for: Self.peer) == nil)
        #expect(failing.calls.withLock { $0 } == 2)
        #expect(c2.interface(for: Self.peer) == nil)
        #expect(failing.calls.withLock { $0 } == 4)
    }

    /// 忘れたアドレスは次に引き直す。
    @Test func forgottenRouteIsLookedUpAgain() {
        let fake = Fake(["utun4"])
        let cache = fake.cache()
        cache.remember("utun4", for: Self.peer)
        cache.forget(Self.peer)
        #expect(cache.interface(for: Self.peer) == "utun4")
        #expect(fake.calls.withLock { $0 } == 1)
    }
}
