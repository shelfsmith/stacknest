// SPDX-License-Identifier: MIT
import Foundation
import HTTPTypes
import Hummingbird
import LibraryServerAPI

/// 状態と code を持つエラーを `{"error":{"message","code"}}`（`SearchQueryErrorBody` と同じ形）で返す包み。
/// 文は投げる時点（ハンドラの中＝`LanguageMiddleware` の言語の内側）で組んでおき、ここでは JSON にするだけ。
struct CodedErrorResponse: Error, HTTPResponseError {
    let status: HTTPResponse.Status
    let code: String
    let message: String
    /// 応答に足す見出し（`Retry-After` など）。
    let headers: HTTPFields

    init(status: HTTPResponse.Status, code: String, message: String, headers: HTTPFields = [:]) {
        self.status = status
        self.code = code
        self.message = message
        self.headers = headers
    }

    func response(from request: Request, context: some RequestContext) throws -> Response {
        let data = try JSONEncoder().encode(SearchQueryErrorBody(message: message, code: code))
        var headers = self.headers
        headers[.contentType] = "application/json; charset=utf-8"
        return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}
