// SPDX-License-Identifier: MIT
import AppCore
import Foundation
import HTTPTypes
import Hummingbird
import LibraryServerAPI
import NIOCore

/// 外部ビューアからの開き直しの頼みの結果。
public enum ViewerReopenResult: Sendable, Equatable {
    /// 本を渡し直した。
    case handedOver
    /// 用意に時間がかかっている。用意は続き、終われば本を渡す。
    case preparing
    /// 設定で許可されていない。
    case disabled
    /// 用意の間に、前の券がすべて無効にされた。
    case ticketInvalidated
    /// アプリが起動の途中。
    case starting
    /// 回数が多すぎる。`retryAfter` は待つ秒数（1 未満は 1 として返す）。
    case tooManyRequests(retryAfter: Int)
    case libraryNotOpen, libraryLocked, bookNotFound, viewerChanged, handoffFailed
}

/// `POST /api/v1/viewer/reopen` の設定。127.0.0.1 の口だけに付ける。
public struct ViewerReopenEndpoint: Sendable {
    let signer: @Sendable () -> ViewerReopenTicketSigner?
    let reopen: @Sendable (ViewerReopenClaim) async -> ViewerReopenResult

    /// - Parameters:
    ///   - signer: 券を確かめる鍵。要求のたびに呼ぶ。秘密が無ければ nil を返す（どの券も 401）。
    ///   - reopen: 券と本文の確かめが済んだ頼みを受ける。設定・起動の途中・回数・本の受け渡しはこの中で決める。
    public init(signer: @escaping @Sendable () -> ViewerReopenTicketSigner?,
                reopen: @escaping @Sendable (ViewerReopenClaim) async -> ViewerReopenResult) {
        self.signer = signer
        self.reopen = reopen
    }
}

/// 要求を確かめて `reopen` を呼び、結果を応答に写す。順は 券 → 本文 → `reopen`。
/// 券・券の中身・秘密は、応答にもログにも出さない。
enum ViewerReopenRoute {
    /// 本文の上限（バイト）。
    static let maxBodyBytes = 1024

    static func handle(_ request: Request, _ context: LibraryRequestContext,
                       endpoint: ViewerReopenEndpoint) async throws -> Response {
        guard let claim = claim(in: request.headers, endpoint: endpoint) else {
            return try refusal(.unauthorized, reason: "invalidTicket")
        }
        try await checkBody(request)
        // The tickets may have been invalidated while the body was arriving.
        guard self.claim(in: request.headers, endpoint: endpoint) == claim else {
            return try refusal(.unauthorized, reason: "invalidTicket")
        }
        return try response(for: await endpoint.reopen(claim))
    }

    /// `Authorization: Bearer <券>` の券の中身。ヘッダが 1 つでない・形が違う・券が通らなければ nil。
    private static func claim(in headers: HTTPFields, endpoint: ViewerReopenEndpoint) -> ViewerReopenClaim? {
        let values = headers[values: .authorization]
        guard values.count == 1, let value = values.first, value.hasPrefix("Bearer ") else { return nil }
        return endpoint.signer()?.claim(from: String(value.dropFirst("Bearer ".count)))
    }

    /// 本文は `version` が 1 の JSON。知らない項目と `Content-Type` は見ない。
    private static func checkBody(_ request: Request) async throws {
        let buffer: ByteBuffer
        do {
            buffer = try await request.body.collect(upTo: maxBodyBytes)
        } catch is NIOTooManyBytesError {
            throw HTTPError(.contentTooLarge)
        }
        guard let body = try? JSONDecoder().decode(ViewerReopenRequestBody.self, from: Data(buffer: buffer)),
              body.version == 1 else { throw HTTPError(.badRequest) }
    }

    private static func response(for result: ViewerReopenResult) throws -> Response {
        switch result {
        case .handedOver: try json(.ok, ViewerReopenReply(result: "handedOver"))
        case .preparing: try json(.accepted, ViewerReopenReply(result: "preparing"))
        case .ticketInvalidated: try refusal(.unauthorized, reason: "invalidTicket")
        case .disabled: try refusal(.forbidden, reason: "disabled")
        case .starting: try refusal(.serviceUnavailable, reason: "starting", retryAfter: 1)
        case .tooManyRequests(let seconds):
            try refusal(.tooManyRequests, reason: "tooManyRequests", retryAfter: max(1, seconds))
        case .libraryNotOpen: try refusal(.conflict, reason: "libraryNotOpen")
        case .libraryLocked: try refusal(.conflict, reason: "libraryLocked")
        case .viewerChanged: try refusal(.conflict, reason: "viewerChanged")
        case .bookNotFound: try refusal(.notFound, reason: "bookNotFound")
        case .handoffFailed: try refusal(.internalServerError, reason: "handoffFailed")
        }
    }

    private static func refusal(_ status: HTTPResponse.Status, reason: String, retryAfter: Int? = nil) throws -> Response {
        var headers = HTTPFields()
        if let retryAfter { headers[.retryAfter] = String(retryAfter) }
        return try json(status, ViewerReopenRefusal(reason: reason), headers: headers)
    }

    private static func json(_ status: HTTPResponse.Status, _ value: some Encodable,
                             headers: HTTPFields = [:]) throws -> Response {
        let data = try JSONEncoder().encode(value)
        var headers = headers
        headers[.contentType] = "application/json; charset=utf-8"
        return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}

private struct ViewerReopenRequestBody: Decodable {
    let version: Int
}
