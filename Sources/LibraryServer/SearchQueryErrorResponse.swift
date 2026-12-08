// SPDX-License-Identifier: MIT
import Foundation
import HTTPTypes
import Hummingbird
import LibraryServerAPI
import LibraryStore

/// G76: books・facets の正規表現のエラーを 400 `{"error":{"message","code"}}` で返す包み。
/// 文は投げる時点（ハンドラの中＝`LanguageMiddleware` の言語の内側）で組んでおき、ここでは JSON にするだけ。
struct SearchQueryErrorResponse: Error, HTTPResponseError {
    let code: String
    let message: String

    init(_ error: SearchQueryError) {
        self.code = error.code
        self.message = error.localizedMessage
    }

    var status: HTTPResponse.Status { .badRequest }

    func response(from request: Request, context: some RequestContext) throws -> Response {
        let data = try JSONEncoder().encode(SearchQueryErrorBody(message: message, code: code))
        var headers = HTTPFields()
        headers[.contentType] = "application/json; charset=utf-8"
        return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}

/// 検索を呼ぶ処理の `SearchQueryError` を `SearchQueryErrorResponse` に写す（books・facets で共用）。
func mappingSearchQueryErrors<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let e as SearchQueryError {
        throw SearchQueryErrorResponse(e)
    }
}
