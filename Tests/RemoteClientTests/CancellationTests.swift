// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import RemoteClient

/// G74 Task 1: 取り消しの判定を 1 か所（`Cancellation.isCancellation`）に集める。
@Suite("Cancellation.isCancellation")
struct CancellationClassificationTests {
    @Test func cancellationErrorIsCancellation() {
        #expect(Cancellation.isCancellation(CancellationError()))
    }
    @Test func remoteClientCancelledIsCancellation() {
        #expect(Cancellation.isCancellation(RemoteClientError.cancelled))
    }
    @Test func urlErrorCancelledIsCancellation() {
        #expect(Cancellation.isCancellation(URLError(.cancelled)))
    }
    @Test func offlineURLErrorIsNotCancellation() {
        #expect(!Cancellation.isCancellation(URLError(.notConnectedToInternet)))
    }
    @Test func timeoutIsNotCancellation() {
        #expect(!Cancellation.isCancellation(RemoteClientError.timeout))
    }
    @Test func serverErrorIsNotCancellation() {
        #expect(!Cancellation.isCancellation(RemoteClientError.server(500)))
    }
}

/// 応答を返さずに止めておける URLProtocol。`startLoading` に入ったことを `started` で知らせる。
/// `sendHeadersFirst` が true なら、ヘッダと最初のかたまりだけ送ってから止まる（受信の途中で取り消す場合）。
final class HoldingURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var sendHeadersFirst = false
    nonisolated(unsafe) static var onStart: (@Sendable () -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func startLoading() {
        if Self.sendHeadersFirst {
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(1 << 20)"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(count: RemoteLibraryClient.flushChunkBytes * 2))
        }
        Self.onStart?()
        // Never finish: the request stays in flight until the task is cancelled.
    }
    override func stopLoading() {}
}

@Suite("bookFile cancellation", .serialized)
struct BookFileCancellationTests {
    private func makeClient() -> RemoteLibraryClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HoldingURLProtocol.self]
        return RemoteLibraryClient(baseURL: URL(string: "http://h:8080/")!, deviceToken: "dtok",
                                   session: URLSession(configuration: cfg))
    }

    /// 走らせて、スタブに届いたのを待ってから取り消し、投げたエラーを返す。
    private func runAndCancel(headersFirst: Bool) async -> (any Error)? {
        HoldingURLProtocol.sendHeadersFirst = headersFirst
        let (started, cont) = AsyncStream<Void>.makeStream()
        HoldingURLProtocol.onStart = { cont.yield() }
        defer { HoldingURLProtocol.onStart = nil; HoldingURLProtocol.sendHeadersFirst = false }
        let client = makeClient()
        let task = Task { () -> (any Error)? in
            do {
                let url = try await client.bookFile(libraryUUID: "u1", bookID: 1, libraryToken: nil,
                                                    onProgress: nil)
                try? FileManager.default.removeItem(at: url)
                return nil
            } catch {
                return error
            }
        }
        var it = started.makeAsyncIterator()
        _ = await it.next()
        task.cancel()
        return await task.value
    }

    /// 応答の前で止めて取り消す → `URLError(.cancelled)` を `RemoteClientError.cancelled` に写して投げる。
    @Test func cancelBeforeResponseThrowsRemoteClientCancelled() async {
        let error = await runAndCancel(headersFirst: false)
        #expect((error as? RemoteClientError) == .cancelled, "got \(String(describing: error))")
    }

    /// どの時点で取り消しても、投げたエラーは取り消しと判定される。
    @Test(arguments: [false, true])
    func cancelAtAnyPointIsCancellation(headersFirst: Bool) async {
        let error = await runAndCancel(headersFirst: headersFirst)
        #expect(error.map { Cancellation.isCancellation($0) } == true, "got \(String(describing: error))")
    }
}
