// SPDX-License-Identifier: MIT
#if canImport(Darwin)
import Darwin
#endif
import Synchronization

/// この Mac の経路表で、あるアドレスへ出ていくインターフェースの名前を引く。
/// 経路のソケット（`PF_ROUTE`）に `RTM_GET` を送り、返事の `rtm_index` を `if_indextoname` で名前にする。root は要らない。
/// 区域なしの経路表を引く（区域ごとの経路のずれは、断る向きに働く）。
enum RouteLookup {
    /// 返事を待つ時間の上限。経路のソケットにはほかの経路のメッセージも流れてくるので、読む回数ではなく通しの時間で切る。
    static let replyTimeout: Duration = .milliseconds(200)

    /// 問い合わせの連番（プロセスで一意）。同時に引いても、返事を取り違えない。
    private static let sequence = Atomic<Int32>(0)

    /// `bytes`（IPv4 は 4 バイト・IPv6 は 16 バイト）へ出ていくインターフェースの名前。
    /// 長さがほかのとき・ソケットを開けない・送れない・時間内に返事が無い・経路が無い・名前にできないときは nil。
    /// Darwin でなければ常に nil。
    static func outgoingInterface(forAddressBytes bytes: [UInt8]) -> String? {
        #if canImport(Darwin)
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        let seq = sequence.wrappingAdd(1, ordering: .relaxed).newValue
        guard let message = requestMessage(bytes: bytes, seq: seq) else { return nil }

        let fd = socket(PF_ROUTE, SOCK_RAW, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let sent = message.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard sent == message.count else { return nil }
        guard let index = readReplyIndex(fd: fd, seq: seq) else { return nil }
        return interfaceName(index: index)
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    /// `rt_msghdr` の後ろに宛先と空の `sockaddr_dl` を並べた問い合わせ。
    private static func requestMessage(bytes: [UInt8], seq: Int32) -> [UInt8]? {
        let destination: [UInt8]
        if bytes.count == 4 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: bytes) }
            destination = withUnsafeBytes(of: sin) { Array($0) }
        } else {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: bytes) }
            destination = withUnsafeBytes(of: sin6) { Array($0) }
        }
        var link = sockaddr_dl()
        link.sdl_len = UInt8(MemoryLayout<sockaddr_dl>.size)
        link.sdl_family = sa_family_t(AF_LINK)
        let linkBytes = withUnsafeBytes(of: link) { Array($0) }

        let headerSize = MemoryLayout<rt_msghdr>.size
        let total = headerSize + aligned(destination.count) + aligned(linkBytes.count)
        guard total <= Int(UInt16.max) else { return nil }

        var header = rt_msghdr()
        header.rtm_msglen = UInt16(total)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_addrs = RTA_DST | RTA_IFP
        header.rtm_flags = RTF_UP | RTF_HOST
        header.rtm_pid = getpid()
        header.rtm_seq = seq

        var message = [UInt8](repeating: 0, count: total)
        message.withUnsafeMutableBytes { out in
            withUnsafeBytes(of: header) { out.copyMemory(from: $0) }
            let destinationStart = headerSize
            UnsafeMutableRawBufferPointer(rebasing: out[destinationStart..<destinationStart + destination.count])
                .copyBytes(from: destination)
            let linkStart = headerSize + aligned(destination.count)
            UnsafeMutableRawBufferPointer(rebasing: out[linkStart..<linkStart + linkBytes.count])
                .copyBytes(from: linkBytes)
        }
        return message
    }

    /// 自分の問い合わせ（`rtm_pid`・`rtm_seq`・`RTM_GET`）への返事の `rtm_index`。
    /// 返事が誤り・0・時間切れのときは nil。
    private static func readReplyIndex(fd: Int32, seq: Int32) -> UInt16? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: replyTimeout)
        let pid = getpid()
        var buffer = [UInt8](repeating: 0, count: 2048)

        while true {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { return nil }
            var timeout = timeval(remaining)
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                             socklen_t(MemoryLayout<timeval>.size)) == 0 else { return nil }

            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            let readError = errno
            let step = buffer.withUnsafeBytes {
                replyStep(readCount: count, errorNumber: readError,
                          message: UnsafeRawBufferPointer(rebasing: $0.prefix(max(count, 0))), pid: pid, seq: seq)
            }
            switch step {
            case .readAgain: continue
            case .failed: return nil
            case .found(let index): return index
            }
        }
    }

    /// 1 回の `read` の結果をどう扱うか。
    enum ReplyStep: Equatable {
        /// 次のメッセージを読む（割り込まれた・短すぎる・ほかの問い合わせへの返事）。
        case readAgain
        /// 返事は来ない、または経路が無い。
        case failed
        /// 自分の問い合わせへの返事の `rtm_index`。
        case found(UInt16)
    }

    /// `read` が返した数・`errno`・読んだメッセージから、次の手を決める。
    /// 0 はソケットの終わりで、待っても返事は来ないので、時間切れまで読み続けずに nil にする。
    static func replyStep(readCount count: Int, errorNumber: Int32, message: UnsafeRawBufferPointer,
                          pid: pid_t, seq: Int32) -> ReplyStep {
        if count < 0 { return errorNumber == EINTR ? .readAgain : .failed }   // EAGAIN（時間切れ）ほか
        if count == 0 { return .failed }
        guard message.count >= MemoryLayout<rt_msghdr>.size else { return .readAgain }
        let reply = message.loadUnaligned(as: rt_msghdr.self)
        guard reply.rtm_pid == pid, reply.rtm_seq == seq,
              reply.rtm_type == UInt8(RTM_GET) else { return .readAgain }
        guard reply.rtm_errno == 0, reply.rtm_index != 0 else { return .failed }
        return .found(reply.rtm_index)
    }

    private static func interfaceName(index: UInt16) -> String? {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
        guard if_indextoname(UInt32(index), &name) != nil else { return nil }
        let bytes = name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    /// 経路のメッセージの中のアドレスは 4 バイトの境目にそろえる（長さ 0 のものも 4 バイトを取る）。
    private static func aligned(_ length: Int) -> Int {
        let unit = MemoryLayout<UInt32>.size
        return length > 0 ? (length + unit - 1) / unit * unit : unit
    }
    #endif
}

#if canImport(Darwin)
private extension timeval {
    /// 残りの時間を `SO_RCVTIMEO` の形にする（0 にならないよう最低 1 マイクロ秒）。
    init(_ duration: Duration) {
        let (seconds, attoseconds) = duration.components
        let micro = max(Int64(1), seconds * 1_000_000 + attoseconds / 1_000_000_000_000)
        self.init(tv_sec: Int(micro / 1_000_000), tv_usec: Int32(micro % 1_000_000))
    }
}
#endif

/// 返りの経路の結果を覚える。覚えるのは、門が通した結果（相手のアドレス → インターフェース）を `remember` で
/// 渡したものだけで、5 秒のあいだ引かずに返す。断った結果・引けなかった結果は覚えない。
final class RouteInterfaceCache: Sendable {
    private struct Entry {
        let interface: String
        let expires: ContinuousClock.Instant
    }

    /// 覚えておく数の上限。超えたら期限の過ぎたものを捨て、それでも超えていれば全部捨てる。
    private static let capacity = 256

    private let lifetime: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lookup: @Sendable ([UInt8]) -> String?
    private let entries = Mutex<[[UInt8]: Entry]>([:])

    init(lifetime: Duration = .seconds(5),
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         lookup: @escaping @Sendable ([UInt8]) -> String? = { RouteLookup.outgoingInterface(forAddressBytes: $0) }) {
        self.lifetime = lifetime
        self.now = now
        self.lookup = lookup
    }

    /// `bytes` へ出ていくインターフェース。覚えた結果が期限内ならそれを返し、無ければ引く（nil なら 1 回だけ引き直す）。
    /// 引いた結果はここでは覚えない。
    func interface(for bytes: [UInt8]) -> String? {
        cached(bytes) ?? lookUp(bytes)
    }

    /// 覚えた結果のうち期限内のもの。期限の過ぎたものは捨てて nil を返す。
    func cached(_ bytes: [UInt8]) -> String? {
        let current = now()
        return entries.withLock { table in
            guard let entry = table[bytes] else { return nil }
            if entry.expires > current { return entry.interface }
            table[bytes] = nil
            return nil
        }
    }

    /// 覚えた結果を見ずに引く。nil なら 1 回だけ引き直す。引いた結果は覚えない。
    func lookUp(_ bytes: [UInt8]) -> String? {
        lookup(bytes) ?? lookup(bytes)
    }

    /// 通した結果を覚える（期限はここから 5 秒）。覚えた値を使って通したときは呼ばない（期限を延ばさない）。
    func remember(_ interface: String, for bytes: [UInt8]) {
        let current = now()
        let entry = Entry(interface: interface, expires: current.advanced(by: lifetime))
        entries.withLock { table in
            if table.count >= Self.capacity {
                table = table.filter { $0.value.expires > current }
                if table.count >= Self.capacity { table.removeAll() }
            }
            table[bytes] = entry
        }
    }

    /// 覚えた結果を捨てる（その相手を断ったとき）。
    func forget(_ bytes: [UInt8]) {
        _ = entries.withLock { $0.removeValue(forKey: bytes) }
    }
}
