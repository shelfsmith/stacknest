// SPDX-License-Identifier: MIT
import NIOCore
import NIOEmbedded
import Testing
@testable import LibraryServer

/// 進まない接続を切る部品。時刻はイベントループを進めて作る。
@Suite("Write stall handler")
struct WriteStallHandlerTests {
    private static let timeout = TimeAmount.seconds(60)

    /// 閉じている間は `flush` を止め、書いた分を送り残しにする。
    private final class Valve: ChannelOutboundHandler {
        typealias OutboundIn = ByteBuffer
        var isOpen = false
        func flush(context: ChannelHandlerContext) { if isOpen { context.flush() } }
    }

    private struct Fixture {
        let valve = Valve()
        let loop = EmbeddedEventLoop()
        let channel: EmbeddedChannel

        init() throws {
            channel = EmbeddedChannel(handlers: [valve, WriteStallHandler(timeout: WriteStallHandlerTests.timeout)],
                                      loop: loop)
            try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        }

        func write(_ count: Int) {
            channel.writeAndFlush(ByteBuffer(repeating: 0, count: count), promise: nil)
        }

        /// Kept out of the macro: describing an `EmbeddedChannel` in a failure message traps.
        func expectOpen(_ expected: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
            let isOpen = channel.isActive
            #expect(isOpen == expected, sourceLocation: sourceLocation)
        }

        /// 溜まった分を全部送る。
        func drain() {
            valve.isOpen = true
            channel.flush()
            valve.isOpen = false
        }
    }

    @Test func closesWhenNothingMoves() throws {
        let f = try Fixture()
        f.write(100)
        f.loop.advanceTime(by: .seconds(59))
        f.expectOpen(true)
        f.loop.advanceTime(by: .seconds(1))
        f.expectOpen(false)
    }

    /// 書き足しても、相手が受け取ったことにはならない。
    @Test func addingMoreIsNotProgress() throws {
        let f = try Fixture()
        for _ in 0..<6 {
            f.write(100)
            f.loop.advanceTime(by: .seconds(10))
        }
        f.expectOpen(false)
    }

    /// 送れた分より多く書き足して残りが増えていても、進んだことを見て数え直す。
    @Test func progressStartsTheCountAgain() throws {
        let f = try Fixture()
        f.write(100)
        for size in 2...6 {
            f.loop.advanceTime(by: .seconds(50))
            f.drain()
            f.write(size * 100)
        }
        f.loop.advanceTime(by: .seconds(59))
        f.expectOpen(true)
        f.loop.advanceTime(by: .seconds(16))
        f.expectOpen(false)
    }

    @Test func nothingUnsentIsNotCounted() throws {
        let f = try Fixture()
        f.loop.advanceTime(by: .hours(1))
        f.write(100)
        f.drain()
        f.loop.advanceTime(by: .hours(1))
        f.expectOpen(true)
        // The count starts when something is left again, not when the last write was made.
        f.write(100)
        f.loop.advanceTime(by: .seconds(59))
        f.expectOpen(true)
        f.loop.advanceTime(by: .seconds(1))
        f.expectOpen(false)
    }

    /// 送り残しを持ったまま閉じた接続の時計は、ハンドラを持ち続けない。
    @Test func leavesNoTimerAfterClose() throws {
        let loop = EmbeddedEventLoop()
        weak var left: WriteStallHandler?
        do {
            let handler = WriteStallHandler(timeout: Self.timeout)
            left = handler
            let channel = EmbeddedChannel(handlers: [Valve(), handler], loop: loop)
            try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
            channel.writeAndFlush(ByteBuffer(repeating: 0, count: 100), promise: nil)
            channel.close(promise: nil)
            loop.run()
        }
        #expect(left == nil)
    }
}
