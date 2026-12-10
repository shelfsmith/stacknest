// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Network
@testable import StackNestCLI

/// A minimal HTTP server on 127.0.0.1 for one test. It answers `redirectPath` with a 302 to
/// `/elsewhere` on the same server and every other path with 200 `{}`, and records the paths it saw.
private final class RedirectingServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cli-tests.redirecting-server")
    private let lock = NSLock()
    private var seen: [String] = []
    let redirectPath: String
    private(set) var port: UInt16 = 0

    var paths: [String] { lock.withLock { seen } }

    init(redirectPath: String) throws {
        self.redirectPath = redirectPath
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }

    func stop() { listener.cancel() }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, let text = String(data: data, encoding: .utf8) else { conn.cancel(); return }
            let requestLine = text.split(separator: "\r\n").first ?? ""
            let parts = requestLine.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : ""
            self.lock.withLock { self.seen.append(path) }
            let response: String
            if path == self.redirectPath {
                response = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(self.port)/elsewhere\r\n"
                    + "Content-Length: 0\r\nConnection: close\r\n\r\n"
            } else {
                response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                    + "Content-Length: 2\r\nConnection: close\r\n\r\n{}"
            }
            conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}

@Suite("APIClient redirects")
struct APIClientRedirectTests {
    @Test func redirectIsNotFollowedAndBecomesAnError() throws {
        let server = try RedirectingServer(redirectPath: "/api/v1/me")
        defer { server.stop() }
        try #require(server.port != 0)
        let client = APIClient(endpoint: ResolvedEndpoint(baseURL: "http://127.0.0.1:\(server.port)", token: "t"))
        do {
            _ = try client.me()
            Issue.record("expected an error for a 302 response")
        } catch APIError.http(let status) {
            #expect(status == 302)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(server.paths == ["/api/v1/me"])
    }

    @Test func plainResponseStillSucceeds() throws {
        let server = try RedirectingServer(redirectPath: "/unused")
        defer { server.stop() }
        try #require(server.port != 0)
        let client = APIClient(endpoint: ResolvedEndpoint(baseURL: "http://127.0.0.1:\(server.port)", token: "t"))
        #expect(try client.me() == Data("{}".utf8))
    }
}
