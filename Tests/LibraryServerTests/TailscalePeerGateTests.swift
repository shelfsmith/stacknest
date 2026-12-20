// SPDX-License-Identifier: MIT
import Testing
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import NIOEmbedded
import Synchronization
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// 「Tailscale からの接続だけ受ける」。相手のアドレスと受けた側のアドレスで判定する。
/// 通すのは、相手が Tailscale の範囲で受けた側がこの Mac の Tailscale のアドレスで、相手へ返す経路がそのアドレスを持つ
/// インターフェースを通るとき（相手がこの Mac の Tailscale のアドレスなら経路は引かない）と、両側が loopback のときだけ。
@Suite("Accept only Tailscale peers")
struct TailscalePeerGateTests {

    private static let tsV4 = "100.101.102.103"
    private static let tsV6 = "fd7a:115c:a1e0::abcd"
    private static let localTailscale = [TailscaleLocalAddress(ip: tsV4, interface: "utun4"),
                                         TailscaleLocalAddress(ip: tsV6, interface: "utun4")]
    private static let viaTailscale: @Sendable ([UInt8]) -> String? = { _ in "utun4" }
    private static let viaLAN: @Sendable ([UInt8]) -> String? = { _ in "en0" }
    private static let noRoute: @Sendable ([UInt8]) -> String? = { _ in nil }

    private static func entries(_ ips: [String], _ interface: String = "utun4") -> [TailscaleLocalAddress] {
        ips.map { TailscaleLocalAddress(ip: $0, interface: interface) }
    }

    private static func addr(_ ip: String, _ port: Int = 50000) -> SocketAddress {
        try! SocketAddress(ipAddress: ip, port: port)
    }

    // MARK: - 判定の表

    @Test(arguments: [
        ("100.64.0.1", tsV4),
        ("::ffff:100.64.0.1", "::ffff:\(tsV4)"),
        ("::ffff:100.64.0.1", tsV4),
        ("100.64.0.1", "::ffff:\(tsV4)"),
        ("fd7a:115c:a1e0::1", tsV6),
        ("FD7A:115C:A1E0:0:0:0:0:1", "FD7A:115C:A1E0::ABCD"),
        ("127.0.0.1", "127.0.0.1"),
        ("::1", "::1"),
        ("::ffff:127.0.0.1", "::ffff:127.0.0.1"),
        ("127.0.0.2", "127.0.0.1"),
    ])
    func allowedPeers(_ remote: String, _ local: String) {
        #expect(isAllowedPeer(remote: Self.addr(remote), local: Self.addr(local, 8080),
                              localTailscale: Self.localTailscale, routeInterface: Self.viaTailscale))
    }

    @Test(arguments: [
        ("::ffff:192.168.1.2", "::ffff:192.168.1.10"),
        ("192.168.1.2", tsV4),
        ("::ffff:100.64.0.1", "::ffff:192.168.1.10"),
        ("100.64.0.1", "192.168.1.10"),
        ("fd7a:115c:a1e0::1", "2400:1:2::3"),
        ("100.64.0.1", "100.64.9.9"),
        ("127.0.0.1", "192.168.1.10"),
        ("::1", "2400:1:2::3"),
        ("192.168.1.2", "127.0.0.1"),
        ("fd7a:115c:a1e1::1", tsV6),
    ])
    func rejectedPeers(_ remote: String, _ local: String) {
        #expect(!isAllowedPeer(remote: Self.addr(remote), local: Self.addr(local, 8080),
                               localTailscale: Self.localTailscale, routeInterface: Self.viaTailscale))
    }

    // MARK: - 返りの経路

    /// 返りの経路が、受けた側のアドレスを持つインターフェースのときだけ通す。
    @Test(arguments: [
        ("100.64.0.1", tsV4),
        ("::ffff:100.64.0.1", "::ffff:\(tsV4)"),
        ("fd7a:115c:a1e0::1", tsV6),
    ])
    func replyRouteMustUseTheReceivingInterface(_ remote: String, _ local: String) {
        let r = Self.addr(remote), l = Self.addr(local, 8080)
        #expect(isAllowedPeer(remote: r, local: l, localTailscale: Self.localTailscale, routeInterface: Self.viaTailscale))
        #expect(!isAllowedPeer(remote: r, local: l, localTailscale: Self.localTailscale, routeInterface: Self.viaLAN))
        #expect(!isAllowedPeer(remote: r, local: l, localTailscale: Self.localTailscale, routeInterface: Self.noRoute))
        // 受けた側の項目のインターフェースと比べる（ほかの項目のインターフェースでは通さない）。
        let split = [TailscaleLocalAddress(ip: Self.tsV4, interface: "utun7"),
                     TailscaleLocalAddress(ip: Self.tsV6, interface: "utun7"),
                     TailscaleLocalAddress(ip: "100.70.0.9", interface: "utun4")]
        #expect(!isAllowedPeer(remote: r, local: l, localTailscale: split, routeInterface: Self.viaTailscale))
        // 空の名前は一致としない。
        let empty = Self.entries([Self.tsV4, Self.tsV6], "")
        #expect(!isAllowedPeer(remote: r, local: l, localTailscale: empty, routeInterface: { _ in "" }))
    }

    /// 経路を引くのは相手の正規化したアドレス（`::ffff:` の IPv4 は 4 バイト）。
    @Test func routeIsLookedUpWithCanonicalPeerBytes() {
        let seen = Mutex<[[UInt8]]>([])
        let allowed = isAllowedPeer(remote: Self.addr("::ffff:100.64.0.1"), local: Self.addr(Self.tsV4, 8080),
                                    localTailscale: Self.localTailscale) { bytes in
            seen.withLock { $0.append(bytes) }
            return "utun4"
        }
        #expect(allowed)
        #expect(seen.withLock { $0 } == [[100, 64, 0, 1]])
    }

    /// 相手がこの Mac の Tailscale のアドレス（この Mac の中から Tailscale のアドレスへつないだ）なら、経路を引かずに通す。
    @Test(arguments: [
        (tsV4, tsV4),
        ("::ffff:\(tsV4)", tsV4),
        (tsV6, tsV6),
        (tsV4, tsV6),
    ])
    func ownTailscaleAddressPassesWithoutRouteLookup(_ remote: String, _ local: String) {
        let calls = Mutex(0)
        #expect(isAllowedPeer(remote: Self.addr(remote), local: Self.addr(local, 8080),
                              localTailscale: Self.localTailscale) { _ in
            calls.withLock { $0 += 1 }
            return nil
        })
        #expect(calls.withLock { $0 } == 0)
    }

    /// loopback は今どおり経路を引かない。断る相手も経路を引かない。
    @Test func loopbackAndRefusedPeersDoNotLookUpRoutes() {
        let calls = Mutex(0)
        let counting: ([UInt8]) -> String? = { _ in calls.withLock { $0 += 1 }; return "utun4" }
        #expect(isAllowedPeer(remote: Self.addr("127.0.0.1"), local: Self.addr("127.0.0.1"),
                              localTailscale: Self.localTailscale, routeInterface: counting))
        #expect(isAllowedPeer(remote: Self.addr("::1"), local: Self.addr("::1"),
                              localTailscale: [], routeInterface: counting))
        #expect(!isAllowedPeer(remote: Self.addr("192.168.1.2"), local: Self.addr(Self.tsV4),
                               localTailscale: Self.localTailscale, routeInterface: counting))
        #expect(!isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr("192.168.1.10"),
                               localTailscale: Self.localTailscale, routeInterface: counting))
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func missingAddressesAreRejected() throws {
        let route = Self.viaTailscale
        #expect(!isAllowedPeer(remote: nil, local: Self.addr(Self.tsV4), localTailscale: Self.localTailscale,
                               routeInterface: route))
        #expect(!isAllowedPeer(remote: nil, local: Self.addr("127.0.0.1"), localTailscale: Self.localTailscale,
                               routeInterface: route))
        #expect(!isAllowedPeer(remote: Self.addr("100.64.0.1"), local: nil, localTailscale: Self.localTailscale,
                               routeInterface: route))
        let unix = try SocketAddress(unixDomainSocketPath: "/tmp/x.sock")
        #expect(!isAllowedPeer(remote: unix, local: unix, localTailscale: Self.localTailscale, routeInterface: route))
    }

    /// Tailscale がつながっていない（この Mac の Tailscale のアドレスが無い）ときは loopback だけが通る。
    @Test func withoutLocalTailscaleOnlyLoopbackPasses() {
        #expect(!isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr(Self.tsV4), localTailscale: [],
                               routeInterface: Self.viaTailscale))
        #expect(isAllowedPeer(remote: Self.addr("127.0.0.1"), local: Self.addr("127.0.0.1"), localTailscale: [],
                              routeInterface: Self.viaTailscale))
    }

    /// 一覧に読めない文字列が混ざっても、ほかの項目で判定する。
    @Test func unreadableEntriesAreIgnored() {
        #expect(isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr(Self.tsV4),
                              localTailscale: Self.entries(["", "not-an-address", Self.tsV4]),
                              routeInterface: Self.viaTailscale))
    }

    /// 一覧の側も書き方をそろえてから比べる（`::ffff:` の IPv4・省略しない大文字の IPv6）。
    @Test func localListInOtherNotationsMatches() {
        let list = Self.entries(["::ffff:\(Self.tsV4)", "FD7A:115C:A1E0:0:0:0:0:ABCD"])
        let route = Self.viaTailscale
        #expect(isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr(Self.tsV4), localTailscale: list,
                              routeInterface: route))
        #expect(isAllowedPeer(remote: Self.addr("fd7a:115c:a1e0::1"), local: Self.addr(Self.tsV6), localTailscale: list,
                              routeInterface: route))
        #expect(!isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr("100.64.9.9"), localTailscale: list,
                               routeInterface: route))
    }

    // MARK: - 中間処理を直接呼ぶ

    private func context(remote: String?, local: String?) -> LibraryRequestContext {
        let channel = NIOAsyncTestingChannel()
        channel.remoteAddress = remote.map { Self.addr($0) }
        channel.localAddress = local.map { Self.addr($0, 8080) }
        return LibraryRequestContext(source: .init(channel: channel, logger: Logger(label: "tailscale-peer-test")))
    }

    private func request(_ method: HTTPRequest.Method = .get) -> Request {
        Request(head: HTTPRequest(method: method, scheme: "http", authority: "host:8080", path: "/api/v1/libraries"),
                body: RequestBody(buffer: ByteBuffer()))
    }

    private func run(_ gate: EndpointGateMiddleware, _ context: LibraryRequestContext,
                     _ method: HTTPRequest.Method = .get) async throws -> HTTPResponse.Status {
        try await gate.handle(request(method), context: context) { _, _ in Response(status: .ok) }.status
    }

    private func expectForbidden(_ gate: EndpointGateMiddleware, _ context: LibraryRequestContext,
                                 _ method: HTTPRequest.Method = .get,
                                 sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(sourceLocation: sourceLocation) {
            _ = try await run(gate, context, method)
        } throws: { error in
            (error as? HTTPError)?.status == .forbidden
        }
    }

    @Test func contextKeepsChannelAddresses() {
        let c = context(remote: "::ffff:100.64.0.1", local: "::ffff:\(Self.tsV4)")
        #expect(c.remoteAddress == Self.addr("::ffff:100.64.0.1"))
        #expect(c.localAddress == Self.addr("::ffff:\(Self.tsV4)", 8080))
    }

    @Test func gateRejectsLANPeerWhenOn() async throws {
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { Self.localTailscale },
                                          routeInterface: Self.viaTailscale)
        await expectForbidden(gate, context(remote: "::ffff:192.168.1.2", local: "::ffff:192.168.1.10"))
        await expectForbidden(gate, context(remote: "::ffff:192.168.1.2", local: "::ffff:192.168.1.10"), .head)
        await expectForbidden(gate, context(remote: "::ffff:100.64.0.1", local: "::ffff:192.168.1.10"))
        await expectForbidden(gate, context(remote: nil, local: nil))
        #expect(try await run(gate, context(remote: "::ffff:100.64.0.1", local: "::ffff:\(Self.tsV4)")) == .ok)
        #expect(try await run(gate, context(remote: "::1", local: "::1"), .post) == .ok)
    }

    /// 相手が Tailscale の範囲で受けた側がこの Mac の Tailscale のアドレスでも、返りの経路が LAN なら断る。
    @Test func gateRejectsPeerWhoseReplyRouteIsLAN() async throws {
        let lanRoute = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { Self.localTailscale },
                                              routeInterface: Self.viaLAN)
        await expectForbidden(lanRoute, context(remote: "100.64.0.1", local: Self.tsV4))
        await expectForbidden(lanRoute, context(remote: "::ffff:100.64.0.1", local: "::ffff:\(Self.tsV4)"), .post)
        #expect(try await run(lanRoute, context(remote: Self.tsV4, local: Self.tsV4)) == .ok)
        #expect(try await run(lanRoute, context(remote: "127.0.0.1", local: "127.0.0.1")) == .ok)
        let unknown = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { Self.localTailscale },
                                             routeInterface: Self.noRoute)
        await expectForbidden(unknown, context(remote: "100.64.0.1", local: Self.tsV4))
    }

    /// 通した経路は覚え、断った経路は覚えない（次の要求で引き直す）。
    @Test func gateRemembersOnlyAllowedRoutes() async throws {
        let answer = Mutex<String?>("en0")
        let calls = Mutex(0)
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { Self.localTailscale },
                                          routeInterface: { _ in
                                              calls.withLock { $0 += 1 }
                                              return answer.withLock { $0 }
                                          })
        let tailnet = context(remote: "100.64.0.1", local: Self.tsV4)
        await expectForbidden(gate, tailnet)
        await expectForbidden(gate, tailnet)
        #expect(calls.withLock { $0 } == 2)
        answer.withLock { $0 = "utun4" }
        #expect(try await run(gate, tailnet) == .ok)
        #expect(try await run(gate, tailnet) == .ok)
        #expect(calls.withLock { $0 } == 3)
    }

    @Test func gatePassesEveryoneWhenOff() async throws {
        let off = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { nil })
        #expect(try await run(off, context(remote: "::ffff:192.168.1.2", local: "::ffff:192.168.1.10")) == .ok)
        #expect(try await run(off, context(remote: nil, local: nil)) == .ok)
        let absent = EndpointGateMiddleware(allowedAuthorities: nil)
        #expect(try await run(absent, context(remote: nil, local: nil)) == .ok)
    }

    /// 覚えた経路は、要求が続いても 5 秒で引き直す（覚えた値を使って通しても期限は延ばさない）。
    @Test func rememberedRouteExpiresWhileRequestsContinue() async throws {
        let clock = Mutex(ContinuousClock.now)
        let calls = Mutex(0)
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { Self.localTailscale },
                                          routeInterface: { _ in calls.withLock { $0 += 1 }; return "utun4" },
                                          routeClock: { clock.withLock { $0 } })
        let tailnet = context(remote: "100.64.0.1", local: Self.tsV4)
        #expect(try await run(gate, tailnet) == .ok)
        clock.withLock { $0 = $0.advanced(by: .seconds(4)) }
        #expect(try await run(gate, tailnet) == .ok)
        #expect(calls.withLock { $0 } == 1)
        clock.withLock { $0 = $0.advanced(by: .seconds(2)) }
        #expect(try await run(gate, tailnet) == .ok)
        #expect(calls.withLock { $0 } == 2)
    }

    /// 覚えた経路で断ることになったら、その値を捨てて引き直してから決める（受けた側のインターフェースが変わった場合）。
    @Test func staleRememberedRouteIsLookedUpAgainBeforeRefusing() async throws {
        let peers = Mutex(Self.localTailscale)
        let answer = Mutex("utun4")
        let calls = Mutex(0)
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { peers.withLock { $0 } },
                                          routeInterface: { _ in
                                              calls.withLock { $0 += 1 }
                                              return answer.withLock { $0 }
                                          })
        let tailnet = context(remote: "100.64.0.1", local: Self.tsV4)
        #expect(try await run(gate, tailnet) == .ok)
        peers.withLock { $0 = Self.entries([Self.tsV4, Self.tsV6], "utun7") }
        answer.withLock { $0 = "utun7" }
        #expect(try await run(gate, tailnet) == .ok)
        #expect(calls.withLock { $0 } == 2)
        answer.withLock { $0 = "en0" }
        peers.withLock { $0 = Self.localTailscale }
        await expectForbidden(gate, tailnet)
        #expect(calls.withLock { $0 } == 3)
    }

    /// 閉包は要求のたびに呼ぶ。返す値を変えると次の要求から効く（アプリより後に Tailscale がつながった場合など）。
    @Test func gateReadsSettingOnEachRequest() async throws {
        let state = Mutex<[TailscaleLocalAddress]?>(nil)
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { state.withLock { $0 } },
                                          routeInterface: Self.viaTailscale)
        let lan = context(remote: "192.168.1.2", local: "192.168.1.10")
        let tailnet = context(remote: "100.64.0.1", local: Self.tsV4)

        #expect(try await run(gate, lan) == .ok)
        state.withLock { $0 = [] }   // ON・Tailscale はまだつながっていない
        await expectForbidden(gate, lan)
        await expectForbidden(gate, tailnet)
        state.withLock { $0 = Self.localTailscale }   // Tailscale がつながった
        #expect(try await run(gate, tailnet) == .ok)
        await expectForbidden(gate, lan)
        state.withLock { $0 = nil }   // OFF
        #expect(try await run(gate, lan) == .ok)
    }

    // MARK: - ルーターを通す

    private static let referrerPolicy = HTTPField.Name("Referrer-Policy")!

    private func sharedApp(_ peers: (@Sendable () -> [TailscaleLocalAddress]?)?) -> some ApplicationProtocol {
        LibraryServerCore(config: .init(port: 0, token: "tk", tailscaleOnlyPeers: peers),
                          dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
    }

    /// `.router` の要求には相手のアドレスが無いので、ON なら道を問わず 403（保護のヘッダ付き）。
    @Test func routerRejectsEveryPathWhenOn() async throws {
        try await sharedApp({ [] }).test(.router) { client in
            for uri in ["/api/v1/server/info", "/docs", "/openapi.yaml", "/", "/app.js", "/api/v1/libraries",
                        "/no-such-path"] {
                try await client.execute(uri: uri, method: .get) { r in
                    #expect(r.status == .forbidden, "\(uri)")
                    #expect(r.headers[.xContentTypeOptions] == "nosniff", "\(uri)")
                    #expect(r.headers[Self.referrerPolicy] == "no-referrer", "\(uri)")
                    #expect(r.body.readableBytes == 0, "\(uri)")
                }
            }
        }
    }

    @Test func routerPassesWhenOff() async throws {
        try await sharedApp({ nil }).test(.router) { client in
            try await client.execute(uri: "/api/v1/server/info", method: .get) { r in
                #expect(r.status == .ok)
            }
        }
    }

    /// 本物の HTTP/1.1 では相手と受けた側のアドレスが届く。試験の枠組みは loopback から loopback につなぐので、
    /// ON（Tailscale のアドレスなし）でも通る。
    @Test func liveLoopbackPassesWhenOn() async throws {
        try await sharedApp({ [] }).test(.live) { client in
            try await client.execute(uri: "/api/v1/server/info", method: .get) { r in
                #expect(r.status == .ok)
            }
        }
    }
}
