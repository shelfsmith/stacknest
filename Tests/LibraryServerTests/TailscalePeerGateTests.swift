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
/// 通すのは、相手が Tailscale の範囲で受けた側がこの Mac の Tailscale のアドレスのときと、両側が loopback のときだけ。
@Suite("Accept only Tailscale peers")
struct TailscalePeerGateTests {

    private static let tsV4 = "100.101.102.103"
    private static let tsV6 = "fd7a:115c:a1e0::abcd"
    private static let localTailscale = [tsV4, tsV6]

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
                              localTailscale: Self.localTailscale))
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
                               localTailscale: Self.localTailscale))
    }

    @Test func missingAddressesAreRejected() throws {
        #expect(!isAllowedPeer(remote: nil, local: Self.addr(Self.tsV4), localTailscale: Self.localTailscale))
        #expect(!isAllowedPeer(remote: nil, local: Self.addr("127.0.0.1"), localTailscale: Self.localTailscale))
        #expect(!isAllowedPeer(remote: Self.addr("100.64.0.1"), local: nil, localTailscale: Self.localTailscale))
        let unix = try SocketAddress(unixDomainSocketPath: "/tmp/x.sock")
        #expect(!isAllowedPeer(remote: unix, local: unix, localTailscale: Self.localTailscale))
    }

    /// Tailscale がつながっていない（この Mac の Tailscale のアドレスが無い）ときは loopback だけが通る。
    @Test func withoutLocalTailscaleOnlyLoopbackPasses() {
        #expect(!isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr(Self.tsV4), localTailscale: []))
        #expect(isAllowedPeer(remote: Self.addr("127.0.0.1"), local: Self.addr("127.0.0.1"), localTailscale: []))
    }

    /// 一覧に読めない文字列が混ざっても、ほかの項目で判定する。
    @Test func unreadableEntriesAreIgnored() {
        #expect(isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr(Self.tsV4),
                              localTailscale: ["", "not-an-address", Self.tsV4]))
    }

    /// 一覧の側も書き方をそろえてから比べる（`::ffff:` の IPv4・省略しない大文字の IPv6）。
    @Test func localListInOtherNotationsMatches() {
        let list = ["::ffff:\(Self.tsV4)", "FD7A:115C:A1E0:0:0:0:0:ABCD"]
        #expect(isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr(Self.tsV4), localTailscale: list))
        #expect(isAllowedPeer(remote: Self.addr("fd7a:115c:a1e0::1"), local: Self.addr(Self.tsV6), localTailscale: list))
        #expect(!isAllowedPeer(remote: Self.addr("100.64.0.1"), local: Self.addr("100.64.9.9"), localTailscale: list))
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
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { Self.localTailscale })
        await expectForbidden(gate, context(remote: "::ffff:192.168.1.2", local: "::ffff:192.168.1.10"))
        await expectForbidden(gate, context(remote: "::ffff:192.168.1.2", local: "::ffff:192.168.1.10"), .head)
        await expectForbidden(gate, context(remote: "::ffff:100.64.0.1", local: "::ffff:192.168.1.10"))
        await expectForbidden(gate, context(remote: nil, local: nil))
        #expect(try await run(gate, context(remote: "::ffff:100.64.0.1", local: "::ffff:\(Self.tsV4)")) == .ok)
        #expect(try await run(gate, context(remote: "::1", local: "::1"), .post) == .ok)
    }

    @Test func gatePassesEveryoneWhenOff() async throws {
        let off = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { nil })
        #expect(try await run(off, context(remote: "::ffff:192.168.1.2", local: "::ffff:192.168.1.10")) == .ok)
        #expect(try await run(off, context(remote: nil, local: nil)) == .ok)
        let absent = EndpointGateMiddleware(allowedAuthorities: nil)
        #expect(try await run(absent, context(remote: nil, local: nil)) == .ok)
    }

    /// 閉包は要求のたびに呼ぶ。返す値を変えると次の要求から効く（アプリより後に Tailscale がつながった場合など）。
    @Test func gateReadsSettingOnEachRequest() async throws {
        let state = Mutex<[String]?>(nil)
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { state.withLock { $0 } })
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

    private func sharedApp(_ peers: (@Sendable () -> [String]?)?) -> some ApplicationProtocol {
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
