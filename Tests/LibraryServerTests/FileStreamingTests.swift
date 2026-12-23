// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Darwin
import Hummingbird
import HummingbirdTesting
import LibraryStore
import StackroomFormat
import Synchronization
@testable import LibraryServer

/// 原本を小分けに送る本体の確かめ。接続の終わり方は、実際の口（空きポート）と生のソケットで見る。
@Suite("File streaming")
struct FileStreamingTests {
    private static let megabyte = 1_024 * 1_024

    // MARK: - 実際の口

    /// 1 冊の本を実際の口で出し、`body` に要求の済んだソケット（応答の頭まで読んだもの）を渡す。
    private func withDownload(
        of makeFile: (URL) throws -> Void, limits: RequestLimits = RequestLimits(),
        _ body: @escaping @Sendable (RawClient, URL) async throws -> Void
    ) async throws {
        let fixture = try TestLibraryFixture(name: "Stream", bookCount: 0)
        defer { fixture.cleanup() }
        let url = fixture.outsideDirectory.appendingPathComponent("big.mp4")
        try makeFile(url)
        let id = try fixture.db.insertBookReturningID(
            BookRecord(id: 0, title: "big", path: url.path, dateAdded: Date()))
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib]),
            loadControl: RequestLoadControl(limits: limits)
        ).buildApplication()
        try await app.test(.live) { client in
            let port = try #require(client.port)
            let socket = try RawClient(port: port)
            defer { socket.close() }
            try await socket.request("/api/v1/libraries/\(lib.uuid)/books/\(id)/file")
            try await body(socket, url)
        }
    }

    private static func sparseFile(_ size: Int) -> (URL) throws -> Void {
        { url in
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
    }

    /// 送っている途中で原本が別のファイルに替わっても、開いたときの中身を最後まで送る。
    @Test func replacedFileSendsTheOpenedOne() async throws {
        let original = Data((0..<(24 * Self.megabyte / 8)).flatMap { value in
            withUnsafeBytes(of: UInt64(value)) { Array($0) }
        })
        try await withDownload(of: { try original.write(to: $0) }) { socket, url in
            let other = url.deletingLastPathComponent().appendingPathComponent("other.mp4")
            try Data(repeating: 0xFF, count: Self.megabyte).write(to: other)
            #expect(rename(other.path, url.path) == 0)
            let rest = try await socket.readBody(upTo: original.count)
            #expect(socket.contentLength == original.count)
            // 比べた結果だけを渡す。大きいデータをそのまま渡すと、違ったときに差分の計算が終わらない。
            let isOriginal = rest == original
            #expect(isOriginal, "received \(rest.count) bytes")
        }
    }

    /// 送っている途中で原本が短くなったら、受け手は成功として終わらず、接続が閉じる。
    @Test func truncatedFileEndsTheConnection() async throws {
        let size = 64 * Self.megabyte
        try await withDownload(of: Self.sparseFile(size)) { socket, url in
            #expect(truncate(url.path, off_t(Self.megabyte)) == 0)
            let end = try await socket.drain()
            #expect(socket.contentLength == size)
            #expect(end.closed)
            #expect(end.bytes < size)
        }
    }

    /// 受け取らない相手の接続は、待つ時間が過ぎたら閉じる。
    @Test func stalledReceiverIsClosed() async throws {
        let size = 64 * Self.megabyte
        var limits = RequestLimits()
        limits.writeStallTimeout = .milliseconds(300)
        try await withDownload(of: Self.sparseFile(size), limits: limits) { socket, url in
            let identity = try FileIdentity(url)
            #expect(try await OpenDescriptors.areGone(for: identity))
            let end = try await socket.drain()
            #expect(socket.contentLength == size)
            #expect(end.closed)
            #expect(end.bytes < size)
        }
    }

    /// 少しずつでも受け取っている相手は、待つ時間より長くかかっても閉じない。
    @Test func slowReceiverIsNotClosed() async throws {
        let size = 32 * Self.megabyte
        var limits = RequestLimits()
        limits.writeStallTimeout = .seconds(3)
        try await withDownload(of: Self.sparseFile(size), limits: limits) { socket, _ in
            var received = 0
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .seconds(5) {
                received += try await socket.readBody(upTo: 256 * 1_024).count
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(received < size)
            received += try await socket.readBody(upTo: size - received).count
            #expect(received == size)
        }
    }

    /// 途中で切断した相手の分の記述子は閉じる。
    @Test func closesTheDescriptorAfterDisconnect() async throws {
        try await withDownload(of: Self.sparseFile(64 * Self.megabyte)) { socket, url in
            let identity = try FileIdentity(url)
            #expect(OpenDescriptors.count(for: identity) == 1)
            socket.close()
            #expect(try await OpenDescriptors.areGone(for: identity))
        }
    }

    // MARK: - 本体だけ

    private func withTemporaryFile(_ data: Data, _ body: (URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url)
    }

    private func responseBody(_ url: URL, chunkBytes: Int = 4) throws -> ResponseBody {
        try FileBodyStreamer(url: url, chunkBytes: chunkBytes).responseBody()
    }

    /// 最後まで送った後、書き込みが失敗した後、短くなって投げた後、書かずに捨てた後の、どれでも記述子は閉じる。
    @Test func closesTheDescriptor() async throws {
        for ending in ["finished", "write failed", "truncated", "never written"] {
            try await withTemporaryFile(Data("0123456789".utf8)) { url in
                let identity = try FileIdentity(url)
                do {
                    let body = try responseBody(url)
                    #expect(OpenDescriptors.count(for: identity) == 1, "\(ending)")
                    switch ending {
                    case "finished":
                        let writer = CollectingWriter()
                        try await body.write(writer)
                        #expect(writer.log.withLock { $0.finished })
                    case "write failed":
                        await #expect(throws: CollectingWriter.Failed.self) {
                            try await body.write(CollectingWriter(failAfter: 1))
                        }
                    case "truncated":
                        #expect(truncate(url.path, 4) == 0)
                        let writer = CollectingWriter()
                        await #expect(throws: FileBodyTruncated.self) { try await body.write(writer) }
                        #expect(writer.log.withLock { !$0.finished })
                    default: break
                    }
                }
                #expect(try await OpenDescriptors.areGone(for: identity), "\(ending)")
            }
        }
    }

    /// 開いた後に伸びても、開いたときの大きさちょうどを送る。1 回に送るのは `chunkBytes` まで。
    @Test func grownFileSendsTheOpenedSize() async throws {
        try await withTemporaryFile(Data("0123456789".utf8)) { url in
            let body = try responseBody(url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("more".utf8))
            try handle.close()
            let writer = CollectingWriter()
            #expect(body.contentLength == 10)
            try await body.write(writer)
            #expect(writer.log.withLock { $0.chunks } == ["0123", "4567", "89"])
        }
    }

    /// 通常のファイルでないものは、待たずに投げ、記述子も残さない。
    @Test func refusesWhatIsNotARegularFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipe = directory.appendingPathComponent("pipe")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        for url in [directory, pipe, directory.appendingPathComponent("missing")] {
            #expect(throws: POSIXError.self) { _ = try responseBody(url) }
        }
        #expect(OpenDescriptors.count(for: try FileIdentity(directory)) == 0)
        #expect(OpenDescriptors.count(for: try FileIdentity(pipe)) == 0)
    }
}
