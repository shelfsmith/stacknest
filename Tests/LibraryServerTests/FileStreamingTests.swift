// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Darwin
import Hummingbird
import HummingbirdTesting
import HTTPTypes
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
            #expect(rest == original)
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
        limits.fileStallTimeout = .milliseconds(300)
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
        limits.fileStallTimeout = .milliseconds(800)
        try await withDownload(of: Self.sparseFile(size), limits: limits) { socket, _ in
            var received = 0
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .milliseconds(2_400) {
                received += try await socket.readBody(upTo: 256 * 1_024).count
                try await Task.sleep(for: .milliseconds(50))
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
        try FileBodyStreamer(url: url, chunkBytes: chunkBytes, stallTimeout: .seconds(60))
            .responseBody { Issue.record("The connection must not be closed") }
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

// MARK: - 部品

/// 書かれたものを控える書き手。`failAfter` 回書いたら、次の書き込みは失敗する。
private final class CollectingWriter: ResponseBodyWriter, Sendable {
    struct Failed: Error {}
    let log = Mutex<(chunks: [String], finished: Bool)>(([], false))
    private let failAfter: Int

    init(failAfter: Int = .max) { self.failAfter = failAfter }

    func write(_ buffer: ByteBuffer) async throws {
        try log.withLock {
            guard $0.chunks.count < failAfter else { throw Failed() }
            $0.chunks.append(String(buffer: buffer))
        }
    }

    func finish(_ trailingHeaders: HTTPFields?) async throws { log.withLock { $0.finished = true } }
}

/// ファイルの実体（パスに依らない）。
private struct FileIdentity: Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        device = info.st_dev
        inode = info.st_ino
    }
}

/// このプロセスで開いている記述子のうち、ある実体を指すものを数える。
private enum OpenDescriptors {
    static func count(for identity: FileIdentity) -> Int {
        (0..<getdtablesize()).count { descriptor in
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_dev == identity.device && info.st_ino == identity.inode
        }
    }

    /// 期限までに全部閉じれば true。
    static func areGone(for identity: FileIdentity, within limit: Duration = .seconds(10)) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while count(for: identity) > 0 {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}

/// 受け取る速さを試験が決められる、生のソケットの HTTP の相手。1 つの試験の中で順に使う。
private final class RawClient: @unchecked Sendable {
    private var descriptor: Int32
    /// 頭と一緒に届いた本文。
    private var pending = Data()
    private(set) var contentLength: Int?

    init(port: Int) throws {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo("localhost", String(port), &hints, &list) == 0 else { throw POSIXError(.EHOSTUNREACH) }
        defer { freeaddrinfo(list) }
        var next = list
        while let info = next?.pointee {
            next = info.ai_next
            let candidate = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            guard candidate >= 0 else { continue }
            // A small receive buffer keeps most of the file on the sending side; every wait has a deadline.
            var receiveBuffer: Int32 = 256 * 1_024
            setsockopt(candidate, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
            var noSignal: Int32 = 1
            setsockopt(candidate, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(candidate, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            if connect(candidate, info.ai_addr, info.ai_addrlen) == 0 {
                descriptor = candidate
                return
            }
            Darwin.close(candidate)
        }
        throw POSIXError(.ECONNREFUSED)
    }

    func close() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }

    /// 要求を送り、応答の頭が終わるまで読む。
    func request(_ path: String) async throws {
        try await blocking { [self] in
            let text = "GET \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer tk\r\n\r\n"
            guard send(descriptor, text, text.utf8.count, 0) == text.utf8.count else { throw POSIXError(.EPIPE) }
            var head = Data()
            let blank = Data("\r\n\r\n".utf8)
            while true {
                guard case .data(let data) = receive(1_024) else { throw POSIXError(.ETIMEDOUT) }
                head.append(data)
                guard let end = head.range(of: blank) else { continue }
                pending = Data(head[end.upperBound...])
                let lines = String(decoding: head[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                guard lines[0].contains(" 200 ") else { throw POSIXError(.EBADMSG) }
                contentLength = lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) }
                return
            }
        }
    }

    /// 本文を最大 `count` バイト読む。閉じるか期限が来たら、そこまでの分を返す。
    func readBody(upTo count: Int) async throws -> Data {
        try await blocking { [self] in
            var body = Data(pending.prefix(count))
            pending = Data(pending.dropFirst(count))
            while body.count < count, case .data(let data) = receive(min(256 * 1_024, count - body.count)) {
                body.append(data)
            }
            return body
        }
    }

    /// 接続が閉じるか期限が来るまで読み捨てる。
    func drain() async throws -> (bytes: Int, closed: Bool) {
        try await blocking { [self] in
            var bytes = pending.count
            pending = Data()
            while true {
                switch receive(256 * 1_024) {
                case .data(let data): bytes += data.count
                case .closed: return (bytes, true)
                case .timedOut: return (bytes, false)
                }
                // The whole body arrived: nothing more will come on a kept-alive connection.
                if let contentLength, bytes >= contentLength { return (bytes, false) }
            }
        }
    }

    private enum Received { case data(Data), closed, timedOut }

    private func receive(_ count: Int) -> Received {
        var buffer = [UInt8](repeating: 0, count: count)
        while true {
            let received = recv(descriptor, &buffer, count, 0)
            if received > 0 { return .data(Data(buffer[..<received])) }
            if received == 0 { return .closed }
            if errno == EINTR { continue }
            return errno == EAGAIN ? .timedOut : .closed
        }
    }

    /// ソケットの待ちで協調スレッドをふさがない。
    private func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(with: Result(catching: work)) }
        }
    }
}
