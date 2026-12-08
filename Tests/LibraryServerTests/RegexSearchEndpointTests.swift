// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
import StackroomFormat
import StackNestL10n
@testable import LibraryServer

/// G76 Task 4: books・facets の `q` に正規表現を書いたときの HTTP（400 の本文・`path:` は admin だけ）。
@Suite("G76: regex search over HTTP")
struct RegexSearchEndpointTests {
    private func makeApp(_ lib: ServedLibrary, adminTier: Bool = false) -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: adminTier),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
    }

    private func makeFixture(_ name: String) throws -> TestLibraryFixture {
        let fx = try TestLibraryFixture(name: name, bookCount: 0)
        let now = Date()
        try fx.db.insertBook(BookRecord(id: 1, title: "Dune", author: "Herbert",
                                        path: "/vol/secret-dir/dune.zip", dateAdded: now))
        try fx.db.insertBook(BookRecord(id: 2, title: "Foundation", author: "Asimov",
                                        path: "/vol/other/found.zip", dateAdded: now))
        try fx.db.insertBook(BookRecord(id: 3, title: "a+b&c#d=e", author: "Plus",
                                        path: "/vol/other/plus.zip", dateAdded: now))
        return fx
    }

    /// RFC 3986 の unreserved（英数字と `-._~`）以外をすべて符号化する（`+`・`&`・`#`・`=`・`/` も）。
    private func enc(_ s: String) -> String {
        var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        allowed.formIntersection(.urlQueryAllowed)
        return s.addingPercentEncoding(withAllowedCharacters: allowed)!
    }

    private func containsJapanese(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) }
    }

    private func decodeError(_ response: TestResponse) throws -> SearchQueryErrorBody {
        try JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
    }

    private func decodePage(_ response: TestResponse) throws -> BookPageDTO {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(BookPageDTO.self, from: Data(buffer: response.body))
    }

    // MARK: - books

    @Test func brokenPatternIs400WithCodeAndEnglishMessage() async throws {
        let fx = try makeFixture("RX-BROKEN"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        try await makeApp(lib).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books?q=\(enc("/(ab/"))",
                method: .get, headers: [.authorization: "Bearer R", .acceptLanguage: "en"]
            ) { response in
                #expect(response.status == .badRequest)
                #expect(response.headers[.contentType]?.hasPrefix("application/json") == true)
                let body = try decodeError(response)
                #expect(body.error.code == "invalid_pattern")
                #expect(body.error.message.contains("regular expression"))
                #expect(!containsJapanese(body.error.message))
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books?q=\(enc("/(ab/"))",
                method: .get, headers: [.authorization: "Bearer R", .acceptLanguage: "ja"]
            ) { response in
                #expect(response.status == .badRequest)
                let message = try decodeError(response).error.message
                #expect(containsJapanese(message))
            }
        }
    }

    @Test func eachErrorKindHasItsCode() async throws {
        let fx = try makeFixture("RX-CODES"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let cases: [(String, String)] = [
            ("//", "empty_pattern"),
            ("nope:/x/", "unknown_field"),
            ("/" + String(repeating: "a", count: 300) + "/", "pattern_too_long"),
            ("/", "invalid_pattern"),
        ]
        try await makeApp(lib).test(.router) { client in
            for (q, code) in cases {
                try await client.execute(
                    uri: "/api/v1/libraries/\(lib.uuid)/books?q=\(enc(q))",
                    method: .get, headers: [.authorization: "Bearer R", .acceptLanguage: "en"]
                ) { response in
                    #expect(response.status == .badRequest, "q=\(q)")
                    let body = try decodeError(response)
                    #expect(body.error.code == code, "q=\(q)")
                    #expect(!body.error.message.isEmpty)
                }
            }
        }
    }

    @Test func validPatternReturnsOnlyMatchingBooks() async throws {
        let fx = try makeFixture("RX-OK"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        try await makeApp(lib).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books?q=\(enc("/^Dune/"))",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let ids = try decodePage(response).items.map(\.id)
                #expect(ids == [1])
            }
        }
    }

    @Test func pathSearchIsAdminOnly() async throws {
        let fx = try makeFixture("RX-PATH"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let uri = "/api/v1/libraries/\(lib.uuid)/books?q=\(enc("path:/secret/"))"
        try await makeApp(lib).test(.router) { client in
            for token in ["R", "W"] {
                try await client.execute(uri: uri, method: .get,
                                         headers: [.authorization: "Bearer \(token)", .acceptLanguage: "en"]) { response in
                    #expect(response.status == .badRequest, "token \(token)")
                    let code = try decodeError(response).error.code
                    #expect(code == "path_not_allowed")
                }
            }
        }
        try await makeApp(lib, adminTier: true).test(.router) { client in
            try await client.execute(uri: uri, method: .get, headers: [.authorization: "Bearer W"]) { response in
                #expect(response.status == .ok)
                let ids = try decodePage(response).items.map(\.id)
                #expect(ids == [1])
            }
        }
    }

    /// `+`・`&`・`#`・`=` を符号化して送ると、パターンがそのまま届く（`+` が空白に化けない）。
    @Test func percentEncodedSpecialCharactersReachThePattern() async throws {
        let fx = try makeFixture("RX-ENC"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let q = #"/^a\+b&c#d=e$/"#
        let encoded = enc(q)
        #expect(encoded.contains("%2B") && encoded.contains("%26") && encoded.contains("%23") && encoded.contains("%3D"))
        try await makeApp(lib).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books?q=\(encoded)",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let ids = try decodePage(response).items.map(\.id)
                #expect(ids == [3])
            }
        }
    }

    // MARK: - facets

    @Test func facetsFollowTheSameRules() async throws {
        let fx = try makeFixture("RX-FACET"); defer { fx.cleanup() }
        let lib = fx.servedLibrary()
        let base = "/api/v1/libraries/\(lib.uuid)/facets/author"
        try await makeApp(lib).test(.router) { client in
            try await client.execute(uri: base + "?q=\(enc("/^Dune/"))", method: .get,
                                     headers: [.authorization: "Bearer R"]) { response in
                #expect(response.status == .ok)
                let values = try JSONDecoder().decode([String].self, from: Data(buffer: response.body))
                #expect(values.contains("Herbert"))
                #expect(!values.contains("Asimov"))
            }
            for token in ["R", "W"] {
                try await client.execute(uri: base + "?q=\(enc("path:/secret/"))", method: .get,
                                         headers: [.authorization: "Bearer \(token)"]) { response in
                    #expect(response.status == .badRequest, "token \(token)")
                    let code = try decodeError(response).error.code
                    #expect(code == "path_not_allowed")
                }
            }
            try await client.execute(uri: base + "?q=\(enc("//"))", method: .get,
                                     headers: [.authorization: "Bearer R"]) { response in
                #expect(response.status == .badRequest)
                let code = try decodeError(response).error.code
                #expect(code == "empty_pattern")
            }
        }
        try await makeApp(lib, adminTier: true).test(.router) { client in
            try await client.execute(uri: base + "?q=\(enc("path:/secret/"))", method: .get,
                                     headers: [.authorization: "Bearer W"]) { response in
                #expect(response.status == .ok)
                let values = try JSONDecoder().decode([String].self, from: Data(buffer: response.body))
                #expect(values == ["Herbert"])
            }
        }
    }

    // MARK: - codes and messages

    /// DTO 側の code の一覧（CLI・クライアントが LibraryStore 無しで照合に使う）が `SearchQueryError` と一致する。
    @Test func dtoCodeListMatchesTheStoreErrors() {
        let all: [SearchQueryError] = [.invalidPattern("x"), .unknownField("x"), .emptyPattern,
                                       .patternTooLong, .timedOut, .pathNotAllowed]
        #expect(Set(all.map(\.code)) == SearchQueryErrorBody.codes)
    }

    /// 6 種（と中身が空の invalidPattern）の文が、英語では日本語を含まず、日本語では日本語で、互いに違う。
    @Test func messagesAreLocalizedAndDistinct() {
        let all: [SearchQueryError] = [.invalidPattern("(ab"), .invalidPattern(""), .unknownField("nope"),
                                       .emptyPattern, .patternTooLong, .timedOut, .pathNotAllowed]
        let en = all.map { L10n.searchQueryErrorMessage(code: $0.code, detail: $0.detail, lang: .en) }
        let ja = all.map { L10n.searchQueryErrorMessage(code: $0.code, detail: $0.detail, lang: .ja) }
        for m in en { #expect(!containsJapanese(m), "\(m)") }
        for m in ja { #expect(containsJapanese(m), "\(m)") }
        #expect(Set(en).count == all.count)
        #expect(Set(ja).count == all.count)
        #expect(en[0].contains("(ab"))
        #expect(!en[1].hasSuffix(": "))
        #expect(en[2].contains("nope"))
    }
}
