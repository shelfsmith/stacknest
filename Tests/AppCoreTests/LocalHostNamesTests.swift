// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Synchronization
@testable import AppCore

/// この Mac の名前の集め方。取得の関数・時計を差し替えて確かめる。
@Suite("LocalHostNames collects this Mac's names")
struct LocalHostNamesTests {

    /// 差し替える取得の値（試験から書き換える）。
    final class Sources: Sendable {
        let hostName = Mutex<String?>(nil)
        let localHostName = Mutex<String?>(nil)
        let addresses = Mutex<[String]>([])
        let lookups = Mutex<[String: ReverseLookupResult]>([:])
        let lookupCalls = Mutex<[String]>([])
        let clock = Mutex(Date(timeIntervalSince1970: 1_000_000))

        func make() -> LocalHostNames {
            LocalHostNames(
                hostName: { self.hostName.withLock { $0 } },
                localHostName: { self.localHostName.withLock { $0 } },
                tailscaleAddresses: { self.addresses.withLock { $0 } },
                reverseLookup: { address in
                    self.lookupCalls.withLock { $0.append(address) }
                    return self.lookups.withLock { $0[address] ?? .noName }
                },
                now: { self.clock.withLock { $0 } })
        }

        func advance(_ seconds: TimeInterval) { clock.withLock { $0 += seconds } }
        var callCount: Int { lookupCalls.withLock { $0.count } }
    }

    private func refreshed(_ names: LocalHostNames) -> Set<String> {
        names.refresh()
        names.waitForLookups()
        return names.current
    }

    // MARK: - ホスト名と .local

    @Test func hostNameAndLocalHostNameAreLowercasedWithFirstLabel() {
        let s = Sources()
        s.hostName.withLock { $0 = "Studio-Mac.local" }
        s.localHostName.withLock { $0 = "Studio-Mac" }
        #expect(s.make().current == ["studio-mac.local", "studio-mac"])
    }

    @Test func singleLabelHostNameIsKept() {
        let s = Sources()
        s.hostName.withLock { $0 = "Workshop" }
        #expect(s.make().current == ["workshop"])
    }

    @Test func otherHostNameIsNotKept() {
        let s = Sources()
        s.hostName.withLock { $0 = "foo.example.com" }
        s.localHostName.withLock { $0 = "Studio" }
        #expect(s.make().current == ["studio.local", "studio"])
    }

    @Test func emptyAndAddressShapedNamesAreDropped() {
        let s = Sources()
        s.hostName.withLock { $0 = "" }
        s.localHostName.withLock { $0 = nil }
        #expect(s.make().current.isEmpty)
        s.hostName.withLock { $0 = "::1" }
        #expect(s.make().current.isEmpty)
        s.hostName.withLock { $0 = "192.168.1.2" }
        #expect(s.make().current.isEmpty)
    }

    @Test func onlyAsciiLettersAreLowercased() {
        let s = Sources()
        s.hostName.withLock { $0 = "MAC-İ.local" }   // ASCII でない文字を含む名前は入れない
        s.localHostName.withLock { $0 = "MAC-A" }
        #expect(s.make().current == ["mac-a.local", "mac-a"])
    }

    @Test func refreshRereadsHostNamesSynchronously() {
        let s = Sources()
        s.localHostName.withLock { $0 = "Old" }
        let names = s.make()
        s.localHostName.withLock { $0 = "New" }
        names.refresh()
        #expect(names.current == ["new.local", "new"])
        names.waitForLookups()
    }

    // MARK: - Tailscale の逆引き

    @Test func magicDNSNameIsAddedWithoutTrailingDot() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        s.lookups.withLock { $0 = ["100.64.0.10": .name("Mac.Tailnet-1234.TS.NET.")] }
        #expect(refreshed(s.make()) == ["mac.tailnet-1234.ts.net", "mac"])
    }

    @Test func reverseNameOutsideTsNetIsNotKept() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        s.lookups.withLock { $0 = ["100.64.0.10": .name("host.example.com")] }
        #expect(refreshed(s.make()).isEmpty)
    }

    @Test func failedLookupKeepsLastNameAndThirdMissRemovesIt() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        s.lookups.withLock { $0 = ["100.64.0.10": .name("mac.tailnet.ts.net")] }
        let names = s.make()
        #expect(refreshed(names) == ["mac.tailnet.ts.net", "mac"])
        s.lookups.withLock { $0 = ["100.64.0.10": .failed] }
        #expect(refreshed(names) == ["mac.tailnet.ts.net", "mac"])
        s.lookups.withLock { $0 = ["100.64.0.10": .noName] }
        #expect(refreshed(names) == ["mac.tailnet.ts.net", "mac"])   // 1 回目の取りこぼし
        #expect(refreshed(names) == ["mac.tailnet.ts.net", "mac"])   // 2 回目
        #expect(refreshed(names).isEmpty)                             // 3 回目で消す
    }

    // MARK: - 取りこぼしの数え方（逆引きの結果を直接渡す）

    private typealias Entry = LocalHostNames.MagicDNSEntry
    private static let a = "100.64.0.10"
    private static let macNames: Set<String> = ["mac.tailnet.ts.net", "mac"]

    @Test func oneOrTwoMissesKeepTheNameAndTheThirdRemovesIt() {
        var entries: [String: Entry] = [Self.a: Entry(names: Self.macNames, misses: 0)]
        entries = LocalHostNames.nextEntries(previous: entries, addresses: [Self.a], results: [Self.a: .noName])
        #expect(entries[Self.a] == Entry(names: Self.macNames, misses: 1))
        entries = LocalHostNames.nextEntries(previous: entries, addresses: [Self.a], results: [Self.a: .noName])
        #expect(entries[Self.a] == Entry(names: Self.macNames, misses: 2))
        entries = LocalHostNames.nextEntries(previous: entries, addresses: [Self.a], results: [Self.a: .noName])
        #expect(entries[Self.a] == nil)
    }

    @Test func nameOutsideTsNetCountsAsMiss() {
        let entries = LocalHostNames.nextEntries(previous: [Self.a: Entry(names: Self.macNames, misses: 0)],
                                                 addresses: [Self.a], results: [Self.a: .name("host.example.com")])
        #expect(entries[Self.a] == Entry(names: Self.macNames, misses: 1))
    }

    @Test func successResetsMissCountAndReplacesName() {
        var entries: [String: Entry] = [Self.a: Entry(names: Self.macNames, misses: 2)]
        entries = LocalHostNames.nextEntries(previous: entries, addresses: [Self.a],
                                             results: [Self.a: .name("mac.tailnet.ts.net")])
        #expect(entries[Self.a] == Entry(names: Self.macNames, misses: 0))
        entries = LocalHostNames.nextEntries(previous: entries, addresses: [Self.a], results: [Self.a: .noName])
        #expect(entries[Self.a] == Entry(names: Self.macNames, misses: 1))   // 数えなおした
        entries = LocalHostNames.nextEntries(previous: entries, addresses: [Self.a],
                                             results: [Self.a: .name("new.tailnet.ts.net")])
        #expect(entries[Self.a] == Entry(names: ["new.tailnet.ts.net", "new"], misses: 0))
    }

    @Test func failedDoesNotCountAsMiss() {
        let entries = LocalHostNames.nextEntries(previous: [Self.a: Entry(names: Self.macNames, misses: 2)],
                                                 addresses: [Self.a], results: [Self.a: .failed])
        #expect(entries[Self.a] == Entry(names: Self.macNames, misses: 2))
    }

    @Test func disappearedAddressIsRemovedAtOnce() {
        let entries = LocalHostNames.nextEntries(previous: [Self.a: Entry(names: Self.macNames, misses: 0)],
                                                 addresses: [], results: [:])
        #expect(entries.isEmpty)
    }

    @Test func addressNotLookedUpKeepsItsEntry() {
        let entries = LocalHostNames.nextEntries(previous: [Self.a: Entry(names: Self.macNames, misses: 1)],
                                                 addresses: [Self.a, "fd7a:115c:a1e0::1"],
                                                 results: ["fd7a:115c:a1e0::1": .noName])
        #expect(entries == [Self.a: Entry(names: Self.macNames, misses: 1)])
    }

    @Test func noNameWithoutRememberedNameStaysEmpty() {
        let entries = LocalHostNames.nextEntries(previous: [:], addresses: [Self.a], results: [Self.a: .noName])
        #expect(entries.isEmpty)
    }

    @Test func changedNameReplacesOldOne() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10", "fd7a:115c:a1e0::1"] }
        s.lookups.withLock {
            $0 = ["100.64.0.10": .name("old.tailnet.ts.net"), "fd7a:115c:a1e0::1": .name("old.tailnet.ts.net")]
        }
        let names = s.make()
        #expect(refreshed(names) == ["old.tailnet.ts.net", "old"])
        s.lookups.withLock {
            $0 = ["100.64.0.10": .name("new.tailnet.ts.net"), "fd7a:115c:a1e0::1": .failed]
        }
        // 片方は失敗で前の名前を残す（アドレスごと）
        #expect(refreshed(names) == ["new.tailnet.ts.net", "new", "old.tailnet.ts.net", "old"])
        s.lookups.withLock {
            $0 = ["100.64.0.10": .name("new.tailnet.ts.net"), "fd7a:115c:a1e0::1": .name("new.tailnet.ts.net")]
        }
        #expect(refreshed(names) == ["new.tailnet.ts.net", "new"])
    }

    @Test func namesOfRemovedAddressAreDropped() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        s.lookups.withLock { $0 = ["100.64.0.10": .name("mac.tailnet.ts.net")] }
        let names = s.make()
        #expect(refreshed(names) == ["mac.tailnet.ts.net", "mac"])
        s.addresses.withLock { $0 = [] }
        #expect(refreshed(names).isEmpty)
    }

    @Test func lookupDoesNotRunInInitOrCurrent() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        let names = s.make()
        _ = names.current
        names.waitForLookups()
        #expect(s.callCount == 0)
    }

    // MARK: - 引き直す時

    @Test func periodicCheckLooksUpWhenAddressesChangeOrAfterSixtySeconds() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        s.lookups.withLock {
            $0 = ["100.64.0.10": .name("mac.tailnet.ts.net"), "fd7a:115c:a1e0::1": .name("mac.tailnet.ts.net")]
        }
        let names = s.make()
        names.refresh()   // 起動のとき
        names.waitForLookups()
        #expect(s.callCount == 1)

        s.advance(10); names.checkForChanges(); names.waitForLookups()
        #expect(s.callCount == 1)   // 変わっていない・60 秒たっていない

        s.addresses.withLock { $0 = ["100.64.0.10", "fd7a:115c:a1e0::1"] }
        s.advance(10); names.checkForChanges(); names.waitForLookups()
        #expect(s.callCount == 3)   // アドレスが変わった → 2 つ引く

        s.advance(10); names.checkForChanges(); names.waitForLookups()
        #expect(s.callCount == 3)

        s.advance(50); names.checkForChanges(); names.waitForLookups()
        #expect(s.callCount == 5)   // 前に引いてから 60 秒
    }

    @Test func addressWithoutNameIsRetriedOnTenSecondCheck() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10", "fd7a:115c:a1e0::1"] }
        s.lookups.withLock { $0 = ["fd7a:115c:a1e0::1": .name("mac.tailnet.ts.net")] }
        let names = s.make()
        names.refresh()
        names.waitForLookups()
        #expect(s.callCount == 2)

        s.advance(10); names.checkForChanges(); names.waitForLookups()
        #expect(s.callCount == 3)   // 名前の無いアドレスだけを引き直す
        #expect(s.lookupCalls.withLock { $0.last } == "100.64.0.10")

        s.lookups.withLock {
            $0 = ["100.64.0.10": .name("mac.tailnet.ts.net"), "fd7a:115c:a1e0::1": .name("mac.tailnet.ts.net")]
        }
        s.advance(10); names.checkForChanges(); names.waitForLookups()
        #expect(s.callCount == 4)
        #expect(names.current == ["mac.tailnet.ts.net", "mac"])

        s.advance(10); names.checkForChanges(); names.waitForLookups()
        #expect(s.callCount == 4)   // どちらも名前を覚えた・60 秒たっていない
    }

    @Test func lookupsRunOneAtATimeAndCoalesce() async throws {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        let gate = DispatchSemaphore(value: 0)
        let running = Mutex(0)
        let maxRunning = Mutex(0)
        let calls = Mutex(0)
        let names = LocalHostNames(
            hostName: { nil }, localHostName: { nil },
            tailscaleAddresses: { s.addresses.withLock { $0 } },
            reverseLookup: { _ in
                let n = running.withLock { $0 += 1; return $0 }
                maxRunning.withLock { $0 = max($0, n) }
                let first = calls.withLock { $0 += 1; return $0 == 1 }
                if first { gate.wait() }
                running.withLock { $0 -= 1 }
                return .noName
            },
            now: { s.clock.withLock { $0 } })
        names.refresh()
        // 1 本目が止まっている間に重ねて頼む
        while calls.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        names.refresh()
        names.refresh()
        names.refresh()
        gate.signal()
        names.waitForLookups()
        #expect(maxRunning.withLock { $0 } == 1)
        #expect(calls.withLock { $0 } == 2)   // 重ねた 3 回は 1 回にまとまる
    }

    @Test func startAndStopUpdatingAreIdempotent() {
        let s = Sources()
        s.addresses.withLock { $0 = ["100.64.0.10"] }
        s.lookups.withLock { $0 = ["100.64.0.10": .name("mac.tailnet.ts.net")] }
        let names = s.make()
        names.startUpdating()
        names.startUpdating()
        names.waitForLookups()
        #expect(names.current == ["mac.tailnet.ts.net", "mac"])
        names.stopUpdating()
        names.stopUpdating()
    }
}
