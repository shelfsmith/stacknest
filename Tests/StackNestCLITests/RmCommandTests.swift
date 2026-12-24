// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Network
import LibraryServerAPI
@testable import StackNestCLI

/// A minimal HTTP server on 127.0.0.1 for one test. It lists one library and answers each
/// `DELETE …/books/<id>` with the reply given for that id, and records the ids it saw.
private final class RemovalServer: @unchecked Sendable {
    enum Reply {
        case status(Int, code: String? = nil)
        /// Closes the connection without a response.
        case drop
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "cli-tests.removal-server")
    private let lock = NSLock()
    private var seen: [Int] = []
    private let replies: [Int: Reply]
    private(set) var port: UInt16 = 0

    /// The ids asked to be removed, without repeats (a dropped request may be sent again).
    var removedIDs: [Int] {
        lock.withLock { seen.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
    }

    init(replies: [Int: Reply]) throws {
        self.replies = replies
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
            let parts = (text.split(separator: "\r\n").first ?? "").split(separator: " ")
            guard parts.count > 1 else { conn.cancel(); return }
            let path = parts[1].split(separator: "?").first.map(String.init) ?? ""
            var status = 200
            var body = Data()
            if parts[0] == "DELETE" {
                let id = Int(path.split(separator: "/").last ?? "") ?? -1
                self.lock.withLock { self.seen.append(id) }
                switch self.replies[id] ?? .status(204) {
                case .drop:
                    conn.forceCancel()
                    return
                case .status(let s, let code):
                    status = s
                    if let code { body = Data(#"{"error":{"code":"\#(code)","message":"refused"}}"#.utf8) }
                }
            } else {
                body = (try? JSONEncoder().encode([LibraryDTO(id: "U1", name: "L", locked: false, bookCount: 3)])) ?? Data()
            }
            var response = Data(("HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\n"
                + (status == 204 ? "" : "Content-Length: \(body.count)\r\n") + "Connection: close\r\n\r\n").utf8)
            response.append(body)
            conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}

@Suite("rm: which failures stop the rest")
struct RmCommandTests {
    private final class BundleMarker {}

    private struct Output {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let requested: [Int]
    }

    /// Runs the built `stacknest-cli rm` against a server for this test only. A separate process keeps
    /// its stdout and stderr apart from those of the other tests.
    private func rm(_ ids: [Int], options: [String] = [], lang: String = "ja",
                    replies: [Int: RemovalServer.Reply]) throws -> Output {
        let server = try RemovalServer(replies: replies)
        defer { server.stop() }
        try #require(server.port != 0)
        let proc = Process()
        proc.executableURL = Bundle(for: BundleMarker.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("stacknest-cli")
        proc.arguments = ["rm"] + options + ids.map(String.init)
        var env = ProcessInfo.processInfo.environment
        env["STACKNEST_URL"] = "http://127.0.0.1:\(server.port)"
        env["STACKNEST_TOKEN"] = "t"
        env["STACKNEST_LIBRARY_TOKEN"] = nil
        env["STACKNEST_LANG"] = lang
        proc.environment = env
        // The output is a few lines, so it fits in the pipes' buffers.
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        proc.waitUntilExit()
        return Output(exitCode: proc.terminationStatus,
                      stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                      stderr: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                      requested: server.removedIDs)
    }

    // MARK: - Classification

    @Test func failuresThatAffectEveryBookStopTheBatch() {
        for status in [401, 403, 429, 503] {
            #expect(APIError.http(status: status).stopsBatch, "HTTP \(status)")
        }
        #expect(APIError.network(URLError(.cannotConnectToHost)).stopsBatch)
        for code in RequestLimitCode.allCases {
            #expect(APIError.refused(code: code.rawValue, message: "m").stopsBatch, "\(code)")
        }
        #expect(APIError.refused(code: "path_operations_disabled", message: "m").stopsBatch)
    }

    @Test func failuresOfOneBookDoNotStopTheBatch() {
        #expect(!APIError.notFound.stopsBatch)
        #expect(!APIError.refused(code: "trash_not_acceptable", message: "m").stopsBatch)
        #expect(!APIError.refused(code: "path_not_acceptable", message: "m").stopsBatch)
        #expect(!APIError.http(status: 500).stopsBatch)
        #expect(!APIError.decode(URLError(.cannotParseResponse)).stopsBatch)
    }

    // MARK: - The command

    @Test func accessDeniedStopsAndReportsWhatWasRemoved() throws {
        let r = try rm([1, 2, 3], replies: [2: .status(403)])
        #expect(r.exitCode == 3)
        #expect(r.requested == [1, 2])
        #expect(r.stdout == "削除しました (id=1)\n")
        #expect(r.stderr.hasPrefix("中断しました。削除済み: 1／失敗: なし／結果不明: なし／未処理: 2, 3\nエラー: アクセスが拒否されました（HTTP 403）。"))
        #expect(!r.stderr.contains("(id=2)"))
    }

    @Test func jsonOutputHasTheSameSummaryAndAnEmptyStdout() throws {
        let r = try rm([1, 2, 3], options: ["--json"], replies: [2: .status(403)])
        #expect(r.exitCode == 3)
        #expect(r.stdout.isEmpty)
        #expect(r.stderr.contains("中断しました。削除済み: 1／失敗: なし／結果不明: なし／未処理: 2, 3\n"))
    }

    @Test func summaryIsLocalized() throws {
        let r = try rm([1, 2, 3], lang: "en", replies: [2: .status(403)])
        #expect(r.stderr.hasPrefix("Stopped. Removed: 1 / Failed: none / Unknown: none / Not processed: 2, 3\nError: "))
    }

    @Test func missingBookDoesNotStopTheRest() throws {
        let r = try rm([1, 2, 3], replies: [2: .status(404)])
        #expect(r.exitCode == 1)
        #expect(r.requested == [1, 2, 3])
        #expect(r.stdout == "削除しました (id=1)\n削除しました (id=3)\n")
        #expect(r.stderr.contains("エラー (id=2): "))
        #expect(!r.stderr.contains("中断しました"))
    }

    @Test func fileThatCannotGoToTheTrashDoesNotStopTheRest() throws {
        let r = try rm([1, 2, 3], options: ["--trash"], replies: [2: .status(403, code: "trash_not_acceptable")])
        #expect(r.exitCode == 1)
        #expect(r.requested == [1, 2, 3])
        #expect(r.stderr.contains("[trash_not_acceptable]"))
        #expect(!r.stderr.contains("中断しました"))
    }

    @Test func droppedConnectionLeavesThatBookUnknown() throws {
        let r = try rm([1, 2, 3], replies: [2: .drop])
        #expect(r.exitCode == 2)
        #expect(r.requested == [1, 2])
        #expect(r.stderr.hasPrefix("中断しました。削除済み: 1／失敗: なし／結果不明: 2／未処理: 3\nエラー: サーバに接続できません。"))
    }

    @Test func busyServerStopsAndKeepsEarlierFailures() throws {
        let r = try rm([1, 2, 3], replies: [1: .status(404), 2: .status(503, code: "busy")])
        #expect(r.exitCode == 2)
        #expect(r.requested == [1, 2])
        #expect(r.stderr.contains("エラー (id=1): "))
        #expect(r.stderr.contains("中断しました。削除済み: なし／失敗: 1／結果不明: なし／未処理: 2, 3\n"))
        #expect(r.stderr.hasSuffix("[busy]\n"))
    }
}
