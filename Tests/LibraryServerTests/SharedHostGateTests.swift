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

/// 共有の口の Host。IP アドレス・`localhost`・この Mac の名前（`sharedHostNames` の返す集合）だけを通し、ほかは 403。
/// 閉包が nil なら確かめない。127.0.0.1 の口（`allowedAuthorities` あり）は今の判定のまま。
@Suite("Shared endpoint accepts only known host names")
struct SharedHostGateTests {

    private static let names: Set<String> = ["studio-mac.local", "studio-mac", "mac.tailnet.ts.net", "mac"]

    // MARK: - 判定の表

    @Test(arguments: [
        "192.168.1.20:8080",
        "100.64.0.10:8080",
        "[fd7a:115c::1]:8080",
        "[fe80::1%25en0]:8080",
        "[fe80::1%en0]:8080",
        "[::ffff:192.168.1.2]:80",
        "[::1]",
        "localhost:8080",
        "LOCALHOST",
        "0127.0.0.1:80",   // inet_pton(AF_INET) が受ける形（先頭の 0）
        "studio-mac.local:8080",
        "Studio-Mac.LOCAL",
        "studio-mac",
        "mac.tailnet.ts.net:8080",
        "MAC:8080",
    ])
    func allowedHost(_ authority: String) {
        #expect(isAllowedSharedHost(authority, names: Self.names))
    }

    @Test(arguments: [
        "other.example:8080",
        "other.example",
        "studio-mac.local.:8080",
        "localhost.:8080",
        "1.2.3:80",
        "127.1",
        "[zz::1]",
        "[1.2.3.4]:80",
        "1.2.3.4%en0",
        "[fd7a::1",
        "",
        "user@studio-mac.local",
        "user@192.168.1.20",
        "studio-mac.local:99999",
        "studıo-mac.local",   // ASCII でない文字（dotless i）
        "ＬＯＣＡＬＨＯＳＴ",
        nil,
    ] as [String?])
    func rejectedHost(_ authority: String?) {
        #expect(!isAllowedSharedHost(authority, names: Self.names))
    }

    @Test func emptyNamesStillAcceptAddressesAndLocalhost() {
        #expect(isAllowedSharedHost("192.168.1.20:8080", names: []))
        #expect(isAllowedSharedHost("localhost", names: []))
        #expect(!isAllowedSharedHost("studio-mac.local", names: []))
    }

    // MARK: - 中間処理を直接呼ぶ

    private func context() -> LibraryRequestContext {
        LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(),
                                            logger: Logger(label: "shared-host-gate-test")))
    }

    private func request(_ method: HTTPRequest.Method = .get, authority: String?, path: String = "/",
                         headers: HTTPFields = [:]) -> Request {
        Request(head: HTTPRequest(method: method, scheme: "http", authority: authority, path: path,
                                  headerFields: headers),
                body: RequestBody(buffer: ByteBuffer()))
    }

    private func pass(_ gate: EndpointGateMiddleware, _ request: Request) async throws {
        let response = try await gate.handle(request, context: context()) { _, _ in Response(status: .ok) }
        #expect(response.status == .ok)
    }

    private func expectForbidden(_ gate: EndpointGateMiddleware, _ request: Request,
                                 sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(sourceLocation: sourceLocation) {
            try await pass(gate, request)
        } throws: { error in
            (error as? HTTPError)?.status == .forbidden
        }
    }

    private func sharedGate(_ names: Set<String> = names) -> EndpointGateMiddleware {
        EndpointGateMiddleware(allowedAuthorities: nil, sharedHostNames: { names })
    }

    @Test func unknownHostIsRejectedOnEveryPathAndMethod() async {
        let gate = sharedGate()
        await expectForbidden(gate, request(authority: "other.example:8080", path: "/"))
        await expectForbidden(gate, request(authority: "other.example:8080", path: "/app.js"))
        await expectForbidden(gate, request(authority: "other.example:8080", path: "/api/v1/me"))
        await expectForbidden(gate, request(authority: "other.example:8080", path: "/api/v1/server/info"))
        await expectForbidden(gate, request(.head, authority: "other.example:8080", path: "/"))
        await expectForbidden(gate, request(.post, authority: "other.example:8080", path: "/api/v1/session"))
        await expectForbidden(gate, request(.post, authority: "other.example:8080", path: "/api/v1/session",
                                            headers: [.origin: "http://other.example:8080"]))
    }

    @Test func requestWithoutHostIsRejected() async {
        await expectForbidden(sharedGate(), request(authority: nil))
        await expectForbidden(sharedGate(), request(.post, authority: nil, path: "/api/v1/session"))
    }

    @Test func addressesLocalhostAndNamesPass() async throws {
        let gate = sharedGate()
        for authority in ["192.168.1.20:8080", "[fd7a:115c::1]:8080", "localhost:8080", "studio-mac.local:8080",
                          "mac.tailnet.ts.net"] {
            try await pass(gate, request(authority: authority, path: "/"))
            try await pass(gate, request(authority: authority, path: "/api/v1/me"))
            try await pass(gate, request(.post, authority: authority, path: "/api/v1/session"))
        }
    }

    /// Host が通っても、別のオリジンからの書き込みは今どおり断る。
    @Test func knownHostKeepsOriginCheck() async throws {
        let gate = sharedGate()
        await expectForbidden(gate, request(.post, authority: "studio-mac.local:8080", path: "/api/v1/session",
                                            headers: [.origin: "http://other.example:8080"]))
        try await pass(gate, request(.post, authority: "studio-mac.local:8080", path: "/api/v1/session",
                                     headers: [.origin: "http://studio-mac.local:8080"]))
    }

    @Test func nilClosureDoesNotCheckHost() async throws {
        let gate = EndpointGateMiddleware(allowedAuthorities: nil)
        try await pass(gate, request(authority: "other.example:8080"))
        try await pass(gate, request(.post, authority: nil))
    }

    /// 127.0.0.1 の口は今の authority の判定だけを使う（`sharedHostNames` は見ない）。
    @Test func localEndpointKeepsItsOwnCheck() async throws {
        let calls = Mutex(0)
        let gate = EndpointGateMiddleware(allowedAuthorities: ["127.0.0.1:51234"],
                                          sharedHostNames: { calls.withLock { $0 += 1 }; return ["other.example"] })
        try await pass(gate, request(authority: "127.0.0.1:51234"))
        await expectForbidden(gate, request(authority: "other.example"))
        await expectForbidden(gate, request(authority: "192.168.1.20:51234"))
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func changedNamesApplyFromNextRequest() async throws {
        let state = Mutex<Set<String>>([])
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, sharedHostNames: { state.withLock { $0 } })
        await expectForbidden(gate, request(authority: "mac.tailnet.ts.net"))
        state.withLock { $0 = ["mac.tailnet.ts.net"] }
        try await pass(gate, request(authority: "mac.tailnet.ts.net"))
        state.withLock { $0 = [] }
        await expectForbidden(gate, request(authority: "mac.tailnet.ts.net"))
    }

    /// 「Tailscale からの接続だけ受ける」で断る要求は、Host を見る前に断る。
    @Test func peerCheckRunsFirst() async {
        let calls = Mutex(0)
        let gate = EndpointGateMiddleware(allowedAuthorities: nil, tailscaleOnlyPeers: { [] },
                                          sharedHostNames: { calls.withLock { $0 += 1 }; return [] })
        await expectForbidden(gate, request(authority: "localhost"))
        #expect(calls.withLock { $0 } == 0)
    }

    // MARK: - ルーターを通す（`.router` は authority を `localhost` に固定する）

    @Test func routerConsultsNamesOnEveryRequest() async throws {
        let calls = Mutex(0)
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk", sharedHostNames: { calls.withLock { $0 += 1 }; return [] }),
            dataSource: StaticLibraryDataSource(libraries: [])
        ).buildApplication()
        try await app.test(.router) { client in
            for uri in ["/", "/app.js", "/api/v1/server/info"] {
                try await client.execute(uri: uri, method: .get) { r in
                    #expect(r.status == .ok, "\(uri)")
                }
            }
        }
        #expect(calls.withLock { $0 } == 3)
    }

    @Test func liveRequestWithLocalhostPasses() async throws {
        let app = LibraryServerCore(config: .init(port: 0, token: "tk", sharedHostNames: { [] }),
                                    dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
        try await app.test(.live) { client in
            try await client.execute(uri: "/api/v1/server/info", method: .get) { r in
                #expect(r.status == .ok)
            }
        }
    }
}
