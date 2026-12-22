// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import HTTPTypes
import Hummingbird
import Synchronization
@testable import LibraryServer

/// 書かれたものを控える書き手。`failAfter` 回書いたら、次の書き込みは失敗する。
final class CollectingWriter: ResponseBodyWriter, Sendable {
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

/// `release` するまで、最初の書き込みで止まる書き手。
final class HeldWriter: ResponseBodyWriter, Sendable {
    let log = Mutex<(chunks: [String], finished: Bool)>(([], false))
    private let gate = Mutex<(released: Bool, waiting: CheckedContinuation<Void, Never>?)>((false, nil))

    var isHolding: Bool { gate.withLock { $0.waiting != nil } }

    func release() {
        gate.withLock { state in
            state.released = true
            defer { state.waiting = nil }
            return state.waiting
        }?.resume()
    }

    func write(_ buffer: ByteBuffer) async throws {
        await withCheckedContinuation { continuation in
            let released = gate.withLock { state in
                if !state.released { state.waiting = continuation }
                return state.released
            }
            if released { continuation.resume() }
        }
        log.withLock { $0.chunks.append(String(buffer: buffer)) }
    }

    func finish(_ trailingHeaders: HTTPFields?) async throws { log.withLock { $0.finished = true } }
}

/// 受け取る速さを試験が決められる、生のソケットの HTTP の相手。1 つの試験の中で順に使う。
final class RawClient: @unchecked Sendable {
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

    /// つないですぐ `path` を求める。間に待ちを挟まないので、並んで走る試験で機械が混んでいても、
    /// 要求を送る前に短い無通信の時間が過ぎることがない。
    convenience init(port: Int, requesting path: String) throws {
        try self.init(port: port)
        try sendNow(Self.head(path, token: "tk"))
    }

    func close() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }

    /// 要求を送り、応答の頭が終わるまで読む。200 でなければ投げる。
    func request(_ path: String) async throws {
        try await send(path)
        guard try await readHead().status == 200 else { throw POSIXError(.EBADMSG) }
    }

    /// 要求だけを送る。
    func send(_ path: String, token: String = "tk") async throws {
        try await sendText(Self.head(path, token: token))
    }

    /// 文字をそのまま送る（途中で止めた要求を作るときに使う）。
    func sendText(_ text: String) async throws {
        try await blocking { [self] in try sendNow(text) }
    }

    private func sendNow(_ text: String) throws {
        guard Darwin.send(descriptor, text, text.utf8.count, 0) == text.utf8.count else { throw POSIXError(.EPIPE) }
    }

    private static func head(_ path: String, token: String) -> String {
        "GET \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\n\r\n"
    }

    /// 応答の頭が終わるまで読む。見出しの名前は小文字にして返す。閉じられたら `ECONNRESET`、期限が来たら `ETIMEDOUT` を投げる。
    func readHead() async throws -> (status: Int, headers: [String: String]) {
        try await blocking { [self] in
            var head = Data()
            let blank = Data("\r\n\r\n".utf8)
            while true {
                switch receive(1_024) {
                case .data(let data): head.append(data)
                case .closed: throw POSIXError(.ECONNRESET)
                case .timedOut: throw POSIXError(.ETIMEDOUT)
                }
                guard let end = head.range(of: blank) else { continue }
                pending = Data(head[end.upperBound...])
                let lines = String(decoding: head[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                guard let status = lines[0].split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else {
                    throw POSIXError(.EBADMSG)
                }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                contentLength = headers["content-length"].flatMap { Int($0) }
                return (status, headers)
            }
        }
    }

    /// 本文に `text` が現れるまで読む。閉じるか期限が来たら false。
    func readUntil(_ text: String) async throws -> Bool {
        try await blocking { [self] in
            var body = pending
            pending = Data()
            // Heartbeats keep arriving, so the wait as a whole needs its own deadline.
            let deadline = ContinuousClock.now + .seconds(20)
            while body.range(of: Data(text.utf8)) == nil {
                guard ContinuousClock.now < deadline, case .data(let data) = receive(1_024) else { return false }
                body.append(data)
            }
            return true
        }
    }

    /// `milliseconds` の間、何も届かず閉じもしなければ true。
    func staysSilent(milliseconds: Int32) async throws -> Bool {
        try await blocking { [self] in
            var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            return poll(&entry, 1, milliseconds) == 0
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

/// ファイルの実体（パスに依らない）。
struct FileIdentity: Sendable {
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
enum OpenDescriptors {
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
