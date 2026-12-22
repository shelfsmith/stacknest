// SPDX-License-Identifier: MIT
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import StackNestL10n
import Testing
@testable import LibraryServer

@Suite("Coded limit responses")
struct LimitErrorResponseTests {
    private struct Expected {
        let code: String
        let status: HTTPResponse.Status
        let ja: String
        let en: String
    }

    private static let expected: [RequestLimitCode: Expected] = [
        .busy: Expected(
            code: "busy", status: .serviceUnavailable,
            ja: "サーバが混み合っています。少し待ってからやり直してください。",
            en: "The server is busy. Wait a moment and try again."),
        .tooManyValues: Expected(
            code: "too_many_values", status: .badRequest,
            ja: "絞り込みの値が多すぎます。", en: "Too many filter values."),
        .tooManyConditions: Expected(
            code: "too_many_conditions", status: .badRequest,
            ja: "スマート棚の条件が多すぎます（上限 1234）。",
            en: "Too many smart shelf conditions (limit: 1234)."),
        .valueTooLong: Expected(
            code: "value_too_long", status: .badRequest,
            ja: "文字が長すぎます（上限 1234 字）。",
            en: "The text is too long (limit: 1234 characters)."),
        .tooManyShelves: Expected(
            code: "too_many_shelves", status: .conflict,
            ja: "棚が多すぎます（上限 1234）。", en: "Too many shelves (limit: 1234)."),
        .scanInProgress: Expected(
            code: "scan_in_progress", status: .conflict,
            ja: "このライブラリのスキャンがすでに進んでいます。", en: "A scan of this library is already running."),
        .imageTooLarge: Expected(
            code: "image_too_large", status: .contentTooLarge,
            ja: "画像の画素数が多すぎます。", en: "The image has too many pixels."),
    ]

    @Test(arguments: RequestLimitCode.allCases)
    func statusAndMessage(code: RequestLimitCode) throws {
        let expected = try #require(Self.expected[code])
        let ja = L10nLang.$requestOverride.withValue(.ja) { limitError(code, limit: 1234) }
        let en = L10nLang.$requestOverride.withValue(.en) { limitError(code, limit: 1234) }
        #expect(code.rawValue == expected.code)
        #expect(ja.code == expected.code)
        #expect(ja.status == expected.status)
        #expect(ja.message == expected.ja)
        #expect(en.message == expected.en)
        #expect(ja.headers.isEmpty)
    }

    @Test func busyResponseCarriesRetryAfter() async throws {
        let router = Router()
        router.get("busy") { _, _ -> String in
            throw L10nLang.$requestOverride.withValue(.en) { limitError(.busy, retryAfter: 2) }
        }
        try await Application(router: router).test(.router) { client in
            try await client.execute(uri: "/busy", method: .get) { response in
                #expect(response.status == .serviceUnavailable)
                #expect(response.headers[.retryAfter] == "2")
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                let body = try JSONDecoder().decode([String: [String: String]].self, from: Data(buffer: response.body))
                #expect(body == ["error": [
                    "code": "busy", "message": "The server is busy. Wait a moment and try again.",
                ]])
            }
        }
    }
}
