// SPDX-License-Identifier: MIT
import HTTPTypes
import Hummingbird
import NIOCore

/// 大きい本体を `chunkBytes` ごとに区切って書く。状態・見出し・本文のバイトは変えない。
///
/// 1 回で書くと、相手が受け取り終わるずっと前に応答の末尾まで積まれ、接続が「応答中」でなくなって
/// 無通信の時間で切られる。区切って書けば、次の区切りは前の区切りが受け取られるまで待つので、
/// 送り終わりの近くまで「応答中」のままになる。
struct ChunkedBodyMiddleware<Context: RequestContext>: RouterMiddleware {
    let chunkBytes: Int

    func handle(_ request: Request, context: Context,
                next: (Request, Context) async throws -> Response) async throws -> Response {
        var response = try await next(request, context)
        // A body without a length is a stream, and the bodies of HEAD and 304 responses are empty.
        guard let length = response.body.contentLength, length > chunkBytes else { return response }
        // The length stays the same, so setting the body leaves the headers alone.
        response.body = ResponseBody(contentLength: length) { [body = response.body, chunkBytes] writer in
            try await body.write(ChunkingWriter(parent: writer, chunkBytes: chunkBytes))
        }
        return response
    }
}

/// `chunkBytes` を超える書き込みだけを、写さずに区切って渡す。もともと小分けの本体の書き込みはそのまま通る。
private struct ChunkingWriter: ResponseBodyWriter {
    var parent: any ResponseBodyWriter
    let chunkBytes: Int

    mutating func write(_ buffer: ByteBuffer) async throws {
        var rest = buffer
        while rest.readableBytes > chunkBytes, let chunk = rest.readSlice(length: chunkBytes) {
            try await parent.write(chunk)
        }
        try await parent.write(rest)
    }

    consuming func finish(_ trailingHeaders: HTTPFields?) async throws {
        try await parent.finish(trailingHeaders)
    }
}
