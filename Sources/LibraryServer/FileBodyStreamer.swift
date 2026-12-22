// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import Hummingbird
import NIOCore
import NIOPosix
import Synchronization

/// 送っている途中でファイルが短くなり、約束した長さを送れなくなった。
struct FileBodyTruncated: Error {}

/// ファイルを開いた記述子から小分けに読んで送る、応答の本体。
/// 大きさも中身も開いたときの記述子から取るので、後から別のファイルに替わっても混ざらない。
struct FileBodyStreamer {
    /// 開いたときの大きさ。送る量はこれちょうど（後から伸びた分は送らない）。
    var size: Int { file.size }

    private let file: OpenedFile
    private let chunkBytes: Int
    private let stallTimeout: Duration

    /// `url` を開く。開けない・通常のファイルでないときは投げる。
    init(url: URL, chunkBytes: Int, stallTimeout: Duration) throws {
        file = try OpenedFile(path: url.path)
        self.chunkBytes = max(1, chunkBytes)
        self.stallTimeout = stallTimeout
    }

    /// 応答の本体。相手が `stallTimeout` の間 1 区切りも受け取らなければ `closeConnection` を呼ぶ。
    /// 記述子は、本体を書き終えても、途中で失敗しても、書かずに捨てても、最後の参照が消えたときに閉じる。
    func responseBody(closeConnection: @escaping @Sendable () -> Void) -> ResponseBody {
        ResponseBody(contentLength: size) { [file, chunkBytes, stallTimeout] writer in
            let pending = PendingWrite()
            // The group ends only after the watcher has ended, whether the body finishes or throws.
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer { group.cancelAll() }
                group.addTask { try await pending.watch(timeout: stallTimeout, onStall: closeConnection) }
                var offset = 0
                while offset < file.size {
                    let chunk = try await file.read(at: offset, upTo: min(chunkBytes, file.size - offset))
                    guard chunk.readableBytes > 0 else { throw FileBodyTruncated() }
                    offset += chunk.readableBytes
                    pending.begin()
                    try await writer.write(chunk)
                    pending.end()
                }
                pending.begin()
                try await writer.finish(nil)
                pending.end()
            }
        }
    }
}

/// 相手の受け取りを待っている書き込み。ファイルを読んでいる時間は数えない。
private final class PendingWrite: Sendable {
    // Unlike ContinuousClock, this clock does not count the time the Mac spends asleep.
    private let clock = SuspendingClock()
    private let startedAt = Mutex<SuspendingClock.Instant?>(nil)

    func begin() { startedAt.withLock { $0 = clock.now } }
    func end() { startedAt.withLock { $0 = nil } }

    /// 1 つの書き込みが `timeout` を過ぎても終わらなければ、`onStall` を 1 回呼んで終わる。
    func watch(timeout: Duration, onStall: @Sendable () -> Void) async throws {
        while true {
            let now = clock.now
            let deadline = (startedAt.withLock { $0 } ?? now).advanced(by: timeout)
            if deadline <= now {
                onStall()
                return
            }
            try await Task.sleep(until: deadline, clock: clock)
        }
    }
}

/// 読むために開いた通常のファイル。記述子は `deinit` でだけ閉じるので、読んでいる間に番号が使い回されない。
private final class OpenedFile: Sendable {
    let size: Int
    private let descriptor: Int32

    init(path: String) throws {
        // O_NONBLOCK keeps open() from waiting on a FIFO. The path is already resolved, so a link here is a swap.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.lastError() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let error = Self.lastError()
            close(descriptor)
            throw error
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw POSIXError(.EFTYPE)
        }
        self.descriptor = descriptor
        size = Int(info.st_size)
    }

    deinit { close(descriptor) }

    /// `offset` から最大 `count` バイトを、協調スレッドの外で読む。ファイルの終わりなら空。
    func read(at offset: Int, upTo count: Int) async throws -> ByteBuffer {
        try await NIOThreadPool.singleton.runIfActive { [self] in
            // Keep the descriptor open until pread returns, even if the response is dropped meanwhile.
            try withExtendedLifetime(self) {
                var buffer = ByteBufferAllocator().buffer(capacity: count)
                try buffer.writeWithUnsafeMutableBytes(minimumWritableBytes: count) { raw in
                    while true {
                        let received = pread(descriptor, raw.baseAddress, count, off_t(offset))
                        if received >= 0 { return received }
                        guard errno == EINTR else { throw Self.lastError() }
                    }
                }
                return buffer
            }
        }
    }

    private static func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
