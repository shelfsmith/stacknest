// SPDX-License-Identifier: MIT
import Foundation
import Darwin

/// Tailscale が割り当てるアドレスの範囲の判定（IPv4 `100.64.0.0/10`・IPv6 `fd7a:115c:a1e0::/48`）。
/// `::ffff:` で表した IPv4 は IPv4 として判定する。文字列は数値表記だけを受け付ける。
public enum TailscaleAddress {
    public static func contains(_ address: String) -> Bool {
        guard let bytes = parse(address) else { return false }
        return contains(bytes: bytes)
    }

    /// 4 バイト（IPv4）または 16 バイト（IPv6）のアドレスを判定する。
    public static func contains(bytes: [UInt8]) -> Bool {
        switch bytes.count {
        case 4:
            return bytes[0] == 100 && (bytes[1] & 0xC0) == 64
        case 16:
            if isV4Mapped(bytes) { return contains(bytes: Array(bytes[12..<16])) }
            return bytes[0..<6].elementsEqual([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
        default:
            return false
        }
    }

    /// 数値表記のアドレスをバイト列にする（IPv4 は 4 バイト・IPv6 は 16 バイト）。
    /// ゾーン（`%en0` など）は外してから読む。読めなければ nil。
    /// 読み方は緩い（空のゾーン・IPv4 に付いたゾーンも受ける）ので、渡すのはソケットや `getifaddrs` から得た文字列だけにする。
    /// `::ffff:` で表した IPv4 は 16 バイトのまま返す（比べる前に `canonical` で 4 バイトにそろえる）。
    public static func parse(_ address: String) -> [UInt8]? {
        let host = address.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? address
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return withUnsafeBytes(of: &v4) { Array($0) }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0) }
        }
        return nil
    }

    /// 比べるための形。`::ffff:` で表した IPv4 は 4 バイトにし、ほかはそのまま返す。
    public static func canonical(_ bytes: [UInt8]) -> [UInt8] {
        isV4Mapped(bytes) ? Array(bytes[12..<16]) : bytes
    }

    static func isV4Mapped(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16
            && bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xff && bytes[11] == 0xff
    }
}

/// この Mac の IPv4 / IPv6 アドレス列挙（Web クライアント接続先 URL の提示用）。
/// loopback(lo0) / link-local(fe80::) を除外し、Tailscale → en0 → その他の順で返す。
public enum NetworkInterfaces {
    public enum Family: Sendable, Equatable {
        case ipv4
        case ipv6
    }

    public struct Address: Sendable, Equatable {
        public let interface: String   // "en0" / "utun3" など
        public let ip: String          // "192.168.x.x" / "2400:1:2::3"
        public let family: Family

        public init(interface: String, ip: String, family: Family) {
            self.interface = interface
            self.ip = ip
            self.family = family
        }

        /// URL のホスト部として使える文字列。IPv6 は角括弧で囲む（RFC 2732）。
        public var displayHost: String {
            family == .ipv6 ? "[\(ip)]" : ip
        }

        /// Tailscale のアドレスか（範囲に入り、かつ utun のインターフェースにある）。
        public var isTailscale: Bool {
            interface.hasPrefix("utun") && TailscaleAddress.contains(ip)
        }

        /// loopback のアドレスか（`127.0.0.0/8`・`::1`・`::ffff:127.x.x.x`）。
        var isLoopback: Bool {
            guard let b = TailscaleAddress.parse(ip) else { return interface == "lo0" }
            if b.count == 4 { return b[0] == 127 }
            if TailscaleAddress.isV4Mapped(b) { return b[12] == 127 }
            return b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
        }
    }

    // Tailscale → en0 → その他
    private static func rank(_ a: Address) -> Int {
        if a.isTailscale { return 0 }
        return a.interface == "en0" ? 1 : 2
    }

    /// Tailscale → en0 → その他の順に並べる（IPv4・IPv6 を通して）。同じ順位の中は元の順を保つ。
    public static func ordered(_ addresses: [Address]) -> [Address] {
        addresses.enumerated()
            .sorted { lhs, rhs in
                let (l, r) = (rank(lhs.element), rank(rhs.element))
                return l != r ? l < r : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// 暗号化されない接続になるか（Tailscale でも loopback でもなければ true）。
    public static func needsUnencryptedWarning(_ address: Address) -> Bool {
        !(address.isTailscale || address.isLoopback)
    }

    /// 一覧から接続先を選ぶ。保存済みの選択が一覧にあればそれを、なければ先頭を返す。
    public static func chosenAddress(in addresses: [Address], preferredIP: String?) -> Address? {
        if let preferredIP, let hit = addresses.first(where: { $0.ip == preferredIP }) { return hit }
        return addresses.first
    }

    /// この Mac の今の Tailscale のアドレス（IPv4・IPv6 の数値表記）。呼ぶたびに列挙し直す。
    public static func tailscaleAddressStrings() -> [String] {
        tailscaleAddresses().map(\.ip)
    }

    /// この Mac の今の Tailscale のアドレスと、それを持つインターフェース。呼ぶたびに列挙し直す。
    public static func tailscaleAddresses() -> [Address] {
        enumerate().filter(\.isTailscale)
    }

    public static func ipv4Addresses() -> [Address] {
        ordered(enumerate().filter { $0.family == .ipv4 })
    }

    public static func ipv6Addresses() -> [Address] {
        ordered(enumerate().filter { $0.family == .ipv6 })
    }

    /// IPv4 → IPv6 の順に集めて Tailscale → en0 → その他に並べた統合アドレス一覧。
    public static func addresses() -> [Address] {
        let all = enumerate()
        return ordered(all.filter { $0.family == .ipv4 } + all.filter { $0.family == .ipv6 })
    }

    /// getifaddrs を 1 回だけ呼んで、lo0 と link-local(fe80::) を除いたアドレスを返す。
    private static func enumerate() -> [Address] {
        var result: [Address] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr else { continue }
            let family: Family
            switch Int32(sa.pointee.sa_family) {
            case AF_INET: family = .ipv4
            case AF_INET6: family = .ipv6
            default: continue
            }
            let name = String(cString: ifa.ifa_name)
            guard name != "lo0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            if family == .ipv6 {
                // link-local アドレス(fe80::)を除外
                guard !ip.lowercased().hasPrefix("fe80") else { continue }
            }
            result.append(Address(interface: name, ip: ip, family: family))
        }
        return result
    }
}
