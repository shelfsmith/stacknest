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
            now: { s.clock.withLock { $0 } },
            lookupTimeout: 60)   // 負荷の下でも 1 本目を時間切れにしない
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

    // MARK: - 返らない逆引き

    private static let stuck = "100.64.0.10"
    private static let quick = "100.64.0.20"

    /// `stuck` の逆引きは `release` が鳴るまで返らない（返るときは `stuckResult`）。ほかはすぐ `.ts.net` の名前を返す。
    final class StuckLookup: Sendable {
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex<[String: Int]>([:])
        let stuckResult = Mutex<ReverseLookupResult>(.name("stuck.tailnet.ts.net"))

        func lookup(_ address: String) -> ReverseLookupResult {
            calls.withLock { $0[address, default: 0] += 1 }
            if address == LocalHostNamesTests.stuck {
                release.wait()
                return stuckResult.withLock { $0 }
            }
            return .name("quick.tailnet.ts.net")
        }

        func count(_ address: String) -> Int { calls.withLock { $0[address] ?? 0 } }
    }

    /// 待つ上限。返らない逆引きは semaphore で止まるので、上限を過ぎるほかに抜け道は無い。すぐ返る逆引きは
    /// 負荷の下でもこの上限に届かない長さにする。
    private static let timeout: TimeInterval = 2

    private func makeStuck(_ lookup: StuckLookup, addresses: [String]) -> LocalHostNames {
        LocalHostNames(hostName: { nil }, localHostName: { nil }, tailscaleAddresses: { addresses },
                       reverseLookup: { lookup.lookup($0) }, lookupTimeout: Self.timeout)
    }

    /// 条件が満たされるまで待つ（最大 5 秒）。
    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    }

    @Test func stuckLookupTimesOutAndOtherNamesStillArrive() {
        let lookup = StuckLookup()
        let names = makeStuck(lookup, addresses: [Self.stuck, Self.quick])
        names.refresh()
        names.waitForLookups()
        // 返らないアドレスは失敗として扱い、ほかのアドレスの名前は入る。
        #expect(names.current == ["quick.tailnet.ts.net", "quick"])
        #expect(lookup.count(Self.stuck) == 1)

        // 返っていない問い合わせのあるアドレスには次を出さない。次の回は走る。
        names.refresh()
        names.waitForLookups()
        #expect(lookup.count(Self.stuck) == 1)
        #expect(lookup.count(Self.quick) == 2)

        // 遅れて返った結果は、すぐ頼まれる回でそのアドレスの結果として使う（問い合わせは増やさない）。
        lookup.release.signal()
        waitUntil { names.current.contains("stuck.tailnet.ts.net") }
        names.waitForLookups()
        #expect(lookup.count(Self.stuck) == 1)
        #expect(names.current == ["quick.tailnet.ts.net", "quick", "stuck.tailnet.ts.net", "stuck"])

        // その後は普通に引き直す。
        lookup.release.signal()
        names.refresh()
        names.waitForLookups()
        #expect(lookup.count(Self.stuck) == 2)
    }

    /// 結果はアドレスごとに書く: 先のアドレスの名前は、後のアドレスが返らない間に入る。
    @Test func resultsAreWrittenPerAddress() {
        let lookup = StuckLookup()
        // 並びは文字列の順（`.147` → `.200`）。返らない方を後にする。
        let names = LocalHostNames(hostName: { nil }, localHostName: { nil },
                                   tailscaleAddresses: { [Self.stuck, Self.quick] },
                                   reverseLookup: { address in
                                       lookup.lookup(address == Self.stuck ? Self.quick : Self.stuck)
                                   },
                                   lookupTimeout: 60)   // waitUntil の上限（5 秒）より長い: 名前は後のアドレスが止まっている間にしか入らない
        names.refresh()
        waitUntil { !names.current.isEmpty }
        // 後のアドレスが返らない間に、先のアドレスの名前が入っている。
        #expect(names.current == ["quick.tailnet.ts.net", "quick"])
        lookup.release.signal()
        names.waitForLookups()
    }

    /// 時間切れ（と、返っていない問い合わせのある回）は取りこぼしに数えない: `missLimit` を超えて続いても名前を残す。
    @Test func timedOutLookupKeepsRememberedName() {
        let lookup = StuckLookup()
        let names = makeStuck(lookup, addresses: [Self.stuck])
        lookup.release.signal()   // 1 回目はすぐ返る
        names.refresh()
        names.waitForLookups()
        #expect(names.current == ["stuck.tailnet.ts.net", "stuck"])
        for _ in 0...LocalHostNames.missLimit {   // 1 回目は時間切れ、残りは返っていない問い合わせのある回
            names.refresh()
            names.waitForLookups()
            #expect(names.current == ["stuck.tailnet.ts.net", "stuck"])
        }
        #expect(lookup.count(Self.stuck) == 2)
        lookup.release.signal()
    }

    /// 遅れて返ったら、次の 10 秒・60 秒を待たずに名前が入る。
    @Test func lateResultIsAppliedWithoutWaitingForNextCheck() {
        let lookup = StuckLookup()
        let names = makeStuck(lookup, addresses: [Self.stuck])
        names.refresh()
        names.waitForLookups()
        #expect(names.current.isEmpty)
        lookup.release.signal()   // ここで許可されたとみなす
        waitUntil { !names.current.isEmpty }
        #expect(names.current == ["stuck.tailnet.ts.net", "stuck"])
        #expect(lookup.count(Self.stuck) == 1)
    }

    /// 遅れて返った結果で頼む回は、新しく問い合わせない（名前の無いアドレスが 2 つあっても回が回を呼ばない）。
    @Test(arguments: [ReverseLookupResult.failed, .noName])
    func lateResultsDoNotStartNewLookups(_ result: ReverseLookupResult) {
        let calls = Mutex(0)
        let names = LocalHostNames(
            hostName: { nil }, localHostName: { nil },
            tailscaleAddresses: { ["100.64.0.10", "fd7a:115c:a1e0::1"] },
            reverseLookup: { _ in
                calls.withLock { $0 += 1 }
                Thread.sleep(forTimeInterval: 0.3)   // 待つ上限より必ず遅い
                return result
            },
            lookupTimeout: 0.1)
        names.refresh()
        names.waitForLookups()
        #expect(calls.withLock { $0 } == 2)
        Thread.sleep(forTimeInterval: 1.5)   // 遅れて返った結果とそれで頼まれた回が済む
        names.waitForLookups()
        #expect(calls.withLock { $0 } == 2)
        #expect(names.current.isEmpty)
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
