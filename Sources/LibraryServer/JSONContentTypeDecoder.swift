// SPDX-License-Identifier: MIT
import Foundation
import HTTPTypes
import Hummingbird

/// JSON の本文を受ける道の Content-Type を確かめる。
/// 種類が `application/json` なら通す（`; charset=…` などのパラメータは見ない・大文字小文字は問わない）。
/// 無い・違うときは 415 を投げる。
func requireJSONContentType(_ headers: HTTPFields) throws {
    guard let value = headers[.contentType] else { throw HTTPError(.unsupportedMediaType) }
    let mediaType = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    guard mediaType.trimmingCharacters(in: .whitespaces).lowercased() == "application/json" else {
        throw HTTPError(.unsupportedMediaType)
    }
}

/// `LibraryRequestContext` の本文の読み手。本文を読む前に Content-Type を確かめ、
/// 日付を ISO8601 で読む JSON として復号する。
public struct JSONContentTypeRequestDecoder: RequestDecoder {
    public init() {}

    public func decode<T: Decodable>(_ type: T.Type, from request: Request, context: some RequestContext) async throws -> T {
        try requireJSONContentType(request.headers)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try await decoder.decode(type, from: request, context: context)
    }
}
