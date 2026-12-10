// SPDX-License-Identifier: MIT
import Foundation
import HTTPTypes
import Hummingbird
import LibraryServerAPI
import LibraryStore

/// G76: books・facets の正規表現のエラーを 400 `{"error":{"message","code"}}` で返す包み。
/// 文は投げる時点（ハンドラの中＝`LanguageMiddleware` の言語の内側）で組んでおき、JSON にするのは `CodedErrorResponse`。
struct SearchQueryErrorResponse: Error, HTTPResponseError {
    private let coded: CodedErrorResponse

    init(_ error: SearchQueryError) {
        self.coded = CodedErrorResponse(status: .badRequest, code: error.code, message: error.localizedMessage)
    }

    var code: String { coded.code }
    var message: String { coded.message }
    var status: HTTPResponse.Status { coded.status }

    func response(from request: Request, context: some RequestContext) throws -> Response {
        try coded.response(from: request, context: context)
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
