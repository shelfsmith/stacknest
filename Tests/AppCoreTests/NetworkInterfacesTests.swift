// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import AppCore

@Suite("NetworkInterfaces IPv4 enumeration")
struct NetworkInterfacesTests {
    /// 環境依存のため弱い検証: loopback(lo0) を含まず、各エントリは IPv4 ドット表記。
    @Test func excludesLoopbackAndReturnsIPv4Strings() {
        let addrs = NetworkInterfaces.ipv4Addresses()
        for a in addrs {
            #expect(a.interface != "lo0")
            // IPv4 形式: 4 オクテット・各 0-255
            let parts = a.ip.split(separator: ".")
            #expect(parts.count == 4)
            for p in parts {
                if let n = Int(p) {
                    #expect((0...255).contains(n))
                } else {
                    Issue.record("non-numeric IPv4 octet: \(a.ip)")
                }
            }
            #expect(!a.ip.isEmpty)
            #expect(a.family == .ipv4)
        }
    }
}

@Suite("NetworkInterfaces IPv6 + unified")
struct NetworkInterfacesIPv6Tests {
    @Test func ipv6ExcludesLoopbackAndLinkLocal() {
        for a in NetworkInterfaces.ipv6Addresses() {
            #expect(a.interface != "lo0")
            #expect(!a.ip.lowercased().hasPrefix("fe80"))
            #expect(a.ip.contains(":"))
            #expect(a.family == .ipv6)
        }
    }
    @Test func displayHostBracketsIPv6() {
        let v6 = NetworkInterfaces.Address(interface: "en0", ip: "2400:1:2::3", family: .ipv6)
        #expect(v6.displayHost == "[2400:1:2::3]")
        let v4 = NetworkInterfaces.Address(interface: "en0", ip: "192.168.1.2", family: .ipv4)
        #expect(v4.displayHost == "192.168.1.2")
    }
    @Test func unifiedAddressesAreOrdered() {
        let all = NetworkInterfaces.addresses()
        #expect(NetworkInterfaces.ordered(all) == all)
        // Within the same interface, IPv4 still comes before IPv6.
        for name in Set(all.map(\.interface)) {
            let same = all.filter { $0.interface == name }
            if let firstV6 = same.firstIndex(where: { $0.family == .ipv6 }),
               let lastV4 = same.lastIndex(where: { $0.family == .ipv4 }) {
                #expect(lastV4 < firstV6)
            }
        }
    }
}

@Suite("Tailscale address recognition")
struct TailscaleAddressTests {
    @Test(arguments: [
        "100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1", "FD7A:115C:A1E0::1", "::ffff:100.64.0.1",
    ])
    func inRange(_ ip: String) {
        #expect(TailscaleAddress.contains(ip))
    }

    @Test(arguments: [
        "100.63.255.255", "100.128.0.0", "192.168.1.2", "fd7a:115c:a1e1::1", "::1",
        "", "not-an-address", "::ffff:192.168.1.2",
    ])
    func outOfRange(_ ip: String) {
        #expect(!TailscaleAddress.contains(ip))
    }

    /// IPv4-mapped の IPv6 は 4 バイトに直し、ほかはそのまま返す。
    @Test func canonicalUnwrapsMappedIPv4() throws {
        let mapped = try #require(TailscaleAddress.parse("::ffff:100.64.0.1"))
        let plain = try #require(TailscaleAddress.parse("100.64.0.1"))
        #expect(mapped.count == 16)
        #expect(TailscaleAddress.canonical(mapped) == plain)
        #expect(TailscaleAddress.canonical(plain) == plain)
        let v6 = try #require(TailscaleAddress.parse("fd7a:115c:a1e0::1"))
        #expect(TailscaleAddress.canonical(v6) == v6)
        #expect(TailscaleAddress.canonical([1, 2, 3]) == [1, 2, 3])
    }
}

@Suite("NetworkInterfaces ordering and warnings")
struct NetworkInterfacesOrderingTests {
    typealias A = NetworkInterfaces.Address
    let en0v4 = A(interface: "en0", ip: "192.168.1.2", family: .ipv4)
    let en0v6 = A(interface: "en0", ip: "2400:1:2::3", family: .ipv6)
    let en1v4 = A(interface: "en1", ip: "10.0.0.5", family: .ipv4)
    let tsV4 = A(interface: "utun3", ip: "100.101.102.103", family: .ipv4)
    let tsV6 = A(interface: "utun3", ip: "fd7a:115c:a1e0::abcd", family: .ipv6)
    let otherVPN = A(interface: "utun5", ip: "10.8.0.2", family: .ipv4)
    let en0CGNAT = A(interface: "en0", ip: "100.64.1.1", family: .ipv4)

    @Test func isTailscaleNeedsRangeAndUtun() {
        #expect(tsV4.isTailscale)
        #expect(tsV6.isTailscale)
        #expect(!otherVPN.isTailscale)
        #expect(!en0CGNAT.isTailscale)
        #expect(!en0v4.isTailscale)
    }

    @Test func tailscaleComesBeforeEn0AcrossFamilies() {
        let ordered = NetworkInterfaces.ordered([en0v4, en1v4, otherVPN, en0v6, tsV4, tsV6])
        #expect(ordered == [tsV4, tsV6, en0v4, en0v6, en1v4, otherVPN])
    }

    @Test func otherVPNIsNotPutFirst() {
        let ordered = NetworkInterfaces.ordered([en0v4, otherVPN])
        #expect(ordered.first == en0v4)
    }

    @Test func en0InTailscaleRangeIsNotPutFirst() {
        let ordered = NetworkInterfaces.ordered([en1v4, en0CGNAT, tsV4])
        #expect(ordered == [tsV4, en0CGNAT, en1v4])
    }

    @Test func unencryptedWarning() {
        #expect(!NetworkInterfaces.needsUnencryptedWarning(tsV4))
        #expect(!NetworkInterfaces.needsUnencryptedWarning(tsV6))
        #expect(!NetworkInterfaces.needsUnencryptedWarning(A(interface: "lo0", ip: "127.0.0.1", family: .ipv4)))
        #expect(!NetworkInterfaces.needsUnencryptedWarning(A(interface: "lo0", ip: "::1", family: .ipv6)))
        #expect(NetworkInterfaces.needsUnencryptedWarning(en0v4))
        #expect(NetworkInterfaces.needsUnencryptedWarning(en0v6))
        #expect(NetworkInterfaces.needsUnencryptedWarning(otherVPN))
        #expect(NetworkInterfaces.needsUnencryptedWarning(en0CGNAT))
    }

    @Test func savedChoiceIsKeptRegardlessOfOrder() {
        let list = NetworkInterfaces.ordered([en0v4, tsV4])
        #expect(list.first == tsV4)
        #expect(NetworkInterfaces.chosenAddress(in: list, preferredIP: en0v4.ip) == en0v4)
        #expect(NetworkInterfaces.chosenAddress(in: list, preferredIP: nil) == tsV4)
        #expect(NetworkInterfaces.chosenAddress(in: list, preferredIP: "192.168.9.9") == tsV4)
        #expect(NetworkInterfaces.chosenAddress(in: [], preferredIP: en0v4.ip) == nil)
    }

    @Test func tailscaleAddressStringsAreTailscaleOnly() {
        for ip in NetworkInterfaces.tailscaleAddressStrings() {
            #expect(TailscaleAddress.contains(ip))
        }
    }
}
