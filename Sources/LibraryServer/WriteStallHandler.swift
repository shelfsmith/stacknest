// SPDX-License-Identifier: MIT
import NIOCore

/// 送り残しがあるのに 1 バイトも進まないまま `timeout` が過ぎた接続を、サーバから切る。
///
/// 応答の頭・本体・末尾・ライブ同期のどれでも同じに見る。少しでも進んでいれば、遅くても切らない。
/// 送り残しが無い間（処理中・通知の無いライブ同期）は時計を持たない。
/// 進みは `timeout` の 4 分の 1 ごとに見るので、切るのは止まってから `timeout`〜その 1.25 倍の間になる。
final class WriteStallHandler: ChannelOutboundHandler, RemovableChannelHandler {
    typealias OutboundIn = Any

    private let timeout: TimeAmount
    private let checkInterval: TimeAmount
    /// これまでに受け取った書き込みの量。送り残しを引くと、送れた量になる。
    private var accepted = 0
    /// 最後に進みを見たときの、送れた量と時刻。
    private var sent = 0
    private var progressedAt = NIODeadline.uptimeNanoseconds(0)
    /// 次の確かめ。送り残しがある間だけ仕掛ける。
    private var nextCheck: Scheduled<Void>?

    init(timeout: TimeAmount) {
        self.timeout = timeout
        checkInterval = .nanoseconds(max(1, timeout.nanoseconds / 4))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        // The amount left alone cannot tell progress from new writes, so count what each write adds.
        // Nothing is sent between the two reads: bytes leave only on a flush or when the socket turns writable.
        let before = Self.unsentBytes(context)
        context.write(data, promise: promise)
        accepted += max(0, Self.unsentBytes(context) - before)
    }

    func flush(context: ChannelHandlerContext) {
        context.flush()
        let unsent = Self.unsentBytes(context)
        guard nextCheck == nil, unsent > 0 else { return }
        sent = accepted - unsent
        progressedAt = context.eventLoop.now
        scheduleCheck(context)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        nextCheck?.cancel()
        nextCheck = nil
    }

    private func scheduleCheck(_ context: ChannelHandlerContext) {
        let deadline = min(context.eventLoop.now + checkInterval, progressedAt + timeout)
        nextCheck = context.eventLoop.assumeIsolated().scheduleTask(deadline: deadline) { self.check(context) }
    }

    private func check(_ context: ChannelHandlerContext) {
        nextCheck = nil
        let unsent = Self.unsentBytes(context)
        guard unsent > 0 else { return }
        let now = context.eventLoop.now
        if accepted - unsent > sent {
            sent = accepted - unsent
            progressedAt = now
        } else if now >= progressedAt + timeout {
            // Closing in both directions drops what is still queued instead of waiting for it.
            context.close(promise: nil)
            return
        }
        scheduleCheck(context)
    }

    /// チャネルに積まれて、まだカーネルに渡っていない量。一部だけ送れたときも減る。閉じていれば 0。
    private static func unsentBytes(_ context: ChannelHandlerContext) -> Int {
        (try? context.channel.syncOptions?.getOption(.bufferedWritableBytes)) ?? 0
    }
}
