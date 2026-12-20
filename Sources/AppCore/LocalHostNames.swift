// SPDX-License-Identifier: MIT
import Foundation
import Darwin
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

/// 逆引きの結果。`failed` は名前が無いと決まらなかったとき（DNS に届かないなど）。
public enum ReverseLookupResult: Sendable, Equatable {
    case name(String)
    case noName
    case failed
}

/// この Mac の名前（小文字の集合）。共有の口が受ける Host の名前として使う。
///
/// 集める名前:
/// - `gethostname()` の名前のうち、`.local` で終わるものか 1 ラベルのもの
/// - `SCDynamicStoreCopyLocalHostName` の名前に `.local` を付けたもの
/// - この Mac の Tailscale のアドレスの逆引きのうち、`.ts.net` で終わるもの（末尾の点は除く）
/// - それぞれの最初のラベル
/// 空・IP アドレスの形・ASCII でない文字などを含む名前は入れない。小文字化は ASCII だけ。
///
/// 更新: ホスト名と `.local` の名前は `init` と `refresh()` で同期に取る。逆引きは専用の直列キューで 1 本ずつ行い
/// （走っている間に頼まれた分は 1 回にまとめる）、`startUpdating()` のとき・10 秒ごとの見比べで Tailscale の
/// アドレスが変わったとき・前に引いてから 60 秒たったときに全部のアドレスを引き直す。名前を覚えていないアドレスは、
/// 10 秒ごとの見比べのたびにそのアドレスだけ引き直す。`current` は覚えた集合を返すだけで、名前を引かない。
///
/// 1 本の逆引きは専用のスレッドで行い、`lookupTimeout`（既定 3 秒）で待つのをやめて `failed` として扱う
/// （`getnameinfo` は、macOS のローカルネットワークの許可を待つ間などに返らないことがある）。返っていない
/// 問い合わせがあるアドレスには次の問い合わせを出さず、遅れて返った結果はそのアドレスの次の回の結果として使う
/// （遅れて返ったときは、遅れて返った結果を使うだけの回をすぐ頼む。この回は新しく問い合わせない）。
/// 結果はアドレスごとに書くので、返らないアドレスがあってもほかのアドレスの名前は入る。
///
/// 名前を覚えているアドレスの逆引きが名前を返さなかった（`noName`・`.ts.net` で終わらない名前）ときは、
/// 1 回の取りこぼしとして数え、続けて `missLimit` 回取りこぼしたら消す（この Mac の `getnameinfo` は、DNS に
/// 届かなかったときも `EAI_NONAME` を返すため）。`failed` は数えずに前の名前を残す。名前が取れたら数えなおし、
/// 名前が変わっていれば入れ替える。Tailscale のアドレスの一覧から消えたアドレスの名前はすぐに消す。
public final class LocalHostNames: @unchecked Sendable {
    public static let shared = LocalHostNames()

    static let checkInterval: TimeInterval = 10
    static let lookupInterval: TimeInterval = 60
    static let missLimit = 3

    /// アドレスごとに覚えている名前と、続けて取りこぼした回数。
    struct MagicDNSEntry: Equatable, Sendable {
        var names: Set<String>
        var misses: Int
    }

    private let hostName: @Sendable () -> String?
    private let localHostName: @Sendable () -> String?
    private let tailscaleAddresses: @Sendable () -> [String]
    private let reverseLookup: @Sendable (String) -> ReverseLookupResult
    private let now: @Sendable () -> Date
    private let lookupTimeout: TimeInterval

    private let lookupQueue = DispatchQueue(label: "app.shelfsmith.stacknest.local-host-names.lookup")
    private let timerQueue = DispatchQueue(label: "app.shelfsmith.stacknest.local-host-names.timer")

    // `lock` で守る
    private let lock = NSLock()
    private var localNames: Set<String> = []
    private var magicDNS: [String: MagicDNSEntry] = [:]   // Tailscale のアドレス → 名前
    private var lastAddresses: [String]?
    private var lastLookup: Date?
    private var lookupScheduled = false
    private var lookupRequestedAgain = false
    /// 次の回で引く範囲。頼まれた中でいちばん広いものを取る。
    enum LookupScope: Int, Comparable, Sendable {
        /// 遅れて返った結果を使うだけ（新しく問い合わせない）
        case lateResultsOnly
        /// 名前を覚えていないアドレス（と遅れて返った結果のあるアドレス）
        case addressesWithoutName
        /// 全部のアドレス
        case all

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }
    private var pendingScope: LookupScope = .lateResultsOnly
    private var outstanding: Set<String> = []                   // 返っていない問い合わせのあるアドレス
    private var lateResults: [String: ReverseLookupResult] = [:] // 待つのをやめた後に返った結果
    private var timer: DispatchSourceTimer?

    public convenience init() {
        self.init(hostName: Self.systemHostName, localHostName: Self.systemLocalHostName,
                  tailscaleAddresses: { NetworkInterfaces.tailscaleAddressStrings() },
                  reverseLookup: Self.systemReverseLookup)
    }

    /// 取得の関数を差し替えられる（試験用）。`init` はホスト名と `.local` の名前だけを取り、逆引きはしない。
    public init(hostName: @escaping @Sendable () -> String?,
                localHostName: @escaping @Sendable () -> String?,
                tailscaleAddresses: @escaping @Sendable () -> [String],
                reverseLookup: @escaping @Sendable (String) -> ReverseLookupResult,
                now: @escaping @Sendable () -> Date = { Date() },
                lookupTimeout: TimeInterval = 3) {
        self.lookupTimeout = lookupTimeout
        self.hostName = hostName
        self.localHostName = localHostName
        self.tailscaleAddresses = tailscaleAddresses
        self.reverseLookup = reverseLookup
        self.now = now
        self.localNames = Self.collectLocalNames(hostName: hostName(), localHostName: localHostName())
    }

    deinit {
        timer?.cancel()
    }

    /// 覚えている名前（小文字）。
    public var current: Set<String> {
        lock.withLock { magicDNS.values.reduce(localNames) { $0.union($1.names) } }
    }

    /// ホスト名と `.local` の名前を今取り直し、全部のアドレスの逆引きを裏で頼む。
    public func refresh() {
        let names = Self.collectLocalNames(hostName: hostName(), localHostName: localHostName())
        lock.withLock { localNames = names }
        scheduleLookup(.all)
    }

    /// 引き直しを始める（すぐに 1 回引き、10 秒ごとに見比べる）。何度呼んでもタイマーは 1 つ。
    public func startUpdating() {
        let source = DispatchSource.makeTimerSource(queue: timerQueue)
        source.schedule(deadline: .now() + Self.checkInterval, repeating: Self.checkInterval)
        source.setEventHandler { [weak self] in self?.checkForChanges() }
        lock.withLock {
            timer?.cancel()
            timer = source
        }
        source.resume()
        refresh()
    }

    /// 引き直しを止める。覚えた名前は残す。
    public func stopUpdating() {
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
    }

    /// 10 秒ごとの見比べ。Tailscale のアドレスが変わったか、前に引いてから 60 秒たったら全部を引き直す。
    /// そうでなくても、名前を覚えていないアドレスがあれば、そのアドレスだけを引き直す。
    func checkForChanges() {
        let addresses = tailscaleAddresses().sorted()
        let (due, missing): (Bool, Bool) = lock.withLock {
            let changed = lastAddresses != addresses
            let stale = lastLookup.map { now().timeIntervalSince($0) >= Self.lookupInterval } ?? true
            if changed { lastAddresses = addresses }
            return (changed || stale, addresses.contains { magicDNS[$0] == nil })
        }
        if due {
            refresh()
        } else if missing {
            scheduleLookup(.addressesWithoutName)
        }
    }

    /// 頼んだ逆引きが終わるまで待つ（試験用）。
    func waitForLookups() {
        lookupQueue.sync {}
    }

    private func scheduleLookup(_ scope: LookupScope) {
        let start: Bool = lock.withLock {
            if scope == .all { lastLookup = now() }
            pendingScope = max(pendingScope, scope)
            if lookupScheduled {
                lookupRequestedAgain = true
                return false
            }
            lookupScheduled = true
            return true
        }
        guard start else { return }
        lookupQueue.async { [weak self] in self?.runLookups() }
    }

    private func runLookups() {
        while true {
            let addresses = tailscaleAddresses().sorted()
            let (scope, targets): (LookupScope, [String]) = lock.withLock {
                lastAddresses = addresses
                let scope = pendingScope
                pendingScope = .lateResultsOnly
                switch scope {
                case .all:
                    return (scope, addresses)
                case .addressesWithoutName:
                    return (scope, addresses.filter { magicDNS[$0] == nil || lateResults[$0] != nil })
                case .lateResultsOnly:
                    return (scope, addresses.filter { lateResults[$0] != nil })
                }
            }
            // 一覧から消えたアドレスの名前は、引く前に消す。
            lock.withLock {
                magicDNS = Self.nextEntries(previous: magicDNS, addresses: addresses, results: [:])
                lateResults = lateResults.filter { addresses.contains($0.key) }
            }
            for address in targets {
                guard let result = lookUpWithTimeout(address, launch: scope != .lateResultsOnly) else { continue }
                lock.withLock {
                    magicDNS = Self.nextEntries(previous: magicDNS, addresses: addresses, results: [address: result])
                }
            }
            let again: Bool = lock.withLock {
                if lookupRequestedAgain {
                    lookupRequestedAgain = false
                    return true
                }
                lookupScheduled = false
                return false
            }
            if !again { return }
        }
    }

    /// 1 本の逆引きの結果を手に入れる。前の回に遅れて返った結果があればそれを使い、まだ返っていない問い合わせが
    /// あれば新しく出さずに `failed`。そうでなければ専用のスレッドで引き、`lookupTimeout` を過ぎたら `failed`。
    /// `launch` が false なら新しく問い合わせず、遅れて返った結果が無ければ nil（そのアドレスは書かない）。
    private func lookUpWithTimeout(_ address: String, launch: Bool) -> ReverseLookupResult? {
        enum Start { case use(ReverseLookupResult?), launch }
        let start: Start = lock.withLock {
            if let late = lateResults.removeValue(forKey: address) { return .use(late) }
            guard launch else { return .use(nil) }
            if outstanding.contains(address) { return .use(.failed) }
            outstanding.insert(address)
            return .launch
        }
        if case .use(let result) = start { return result }

        final class Slot: @unchecked Sendable {   // guarded by the owner's lock
            var result: ReverseLookupResult?
            var abandoned = false
        }
        let slot = Slot()
        let done = DispatchSemaphore(value: 0)
        let lookup = reverseLookup
        let thread = Thread { [weak self] in
            let result = lookup(address)
            if let self {
                let late: Bool = self.lock.withLock {
                    self.outstanding.remove(address)
                    if slot.abandoned {
                        self.lateResults[address] = result
                        return true
                    }
                    slot.result = result
                    return false
                }
                // Apply the late result right away. This pass only consumes stored late results and never
                // starts new lookups, so late results cannot keep triggering further passes.
                if late { self.scheduleLookup(.lateResultsOnly) }
            }
            done.signal()
        }
        thread.name = "LocalHostNames reverse lookup"
        thread.start()
        _ = done.wait(timeout: .now() + lookupTimeout)
        return lock.withLock {
            if let result = slot.result { return result }
            slot.abandoned = true
            return .failed
        }
    }

    /// 逆引きの結果から、次に覚える名前を決める。`addresses` に無いアドレスは消し、`results` に無いアドレス
    /// （今回は引かなかったもの）は前のまま残す。
    static func nextEntries(previous: [String: MagicDNSEntry], addresses: [String],
                            results: [String: ReverseLookupResult]) -> [String: MagicDNSEntry] {
        var next: [String: MagicDNSEntry] = [:]
        for address in addresses {
            let old = previous[address]
            guard let result = results[address] else {
                if let old { next[address] = old }
                continue
            }
            let names: Set<String>
            switch result {
            case .name(let name): names = magicDNSNames(from: name)
            case .noName: names = []
            case .failed:
                if let old { next[address] = old }
                continue
            }
            if !names.isEmpty {
                next[address] = MagicDNSEntry(names: names, misses: 0)
            } else if let old, old.misses + 1 < missLimit {
                next[address] = MagicDNSEntry(names: old.names, misses: old.misses + 1)
            }
        }
        return next
    }

    // MARK: - 名前の形

    static func collectLocalNames(hostName: String?, localHostName: String?) -> Set<String> {
        var names = Set<String>()
        if let host = hostName.map(normalized), host.hasSuffix(".local") || !host.contains(".") {
            insert(host, into: &names)
        }
        if let local = localHostName.map(normalized), !local.isEmpty, !local.contains(".") {
            insert(local + ".local", into: &names)
        }
        return names
    }

    static func magicDNSNames(from name: String) -> Set<String> {
        let host = normalized(name)
        guard host.hasSuffix(".ts.net") else { return [] }
        var names = Set<String>()
        insert(host, into: &names)
        return names
    }

    /// 名前とその最初のラベルを入れる（使えない形の名前は入れない）。
    private static func insert(_ name: String, into names: inout Set<String>) {
        guard isUsableName(name) else { return }
        names.insert(name)
        if let first = name.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init),
           isUsableName(first) {
            names.insert(first)
        }
    }

    /// ASCII だけを小文字にし、末尾の点を除く。
    static func normalized(_ name: String) -> String {
        var lowered = String(decoding: name.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 },
                             as: UTF8.self)
        while lowered.hasSuffix(".") { lowered.removeLast() }
        return lowered
    }

    private static let allowedCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789-_.")

    private static func isUsableName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains(".."),
              name.allSatisfy({ allowedCharacters.contains($0) }) else { return false }
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, name, &v4) != 1 && inet_pton(AF_INET6, name, &v6) != 1
    }

    // MARK: - この Mac から取る

    @Sendable static func systemHostName() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return nil }
        return string(fromCString: buffer)
    }

    @Sendable static func systemLocalHostName() -> String? {
        #if canImport(SystemConfiguration)
        return SCDynamicStoreCopyLocalHostName(nil) as String?
        #else
        return nil
        #endif
    }

    private static func string(fromCString buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// 数値表記のアドレスを `getnameinfo`（`NI_NAMEREQD`）で逆引きする。
    @Sendable static func systemReverseLookup(_ address: String) -> ReverseLookupResult {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = AF_UNSPEC
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &info) == 0, let first = info else { return .failed }
        defer { freeaddrinfo(info) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &host, socklen_t(host.count),
                                 nil, 0, NI_NAMEREQD)
        switch status {
        case 0: return .name(string(fromCString: host))
        case EAI_NONAME: return .noName
        default: return .failed
        }
    }
}
