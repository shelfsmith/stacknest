// SPDX-License-Identifier: MIT
import Testing
import Foundation
import ArgumentParser
import LibraryServerAPI
import StackNestL10n
@testable import StackNestCLI

@Suite("APIClient URL 構築")
struct APIClientURLTests {
    let client = APIClient(endpoint: ResolvedEndpoint(baseURL: "http://127.0.0.1:9", token: "t"))

    @Test func librariesURLContainsAPIV1() {
        let url = client.makeURL("/libraries")
        #expect(url.absoluteString == "http://127.0.0.1:9/api/v1/libraries")
    }

    @Test func booksURLContainsAPIV1() {
        let url = client.makeURL("/libraries/abc/books")
        #expect(url.absoluteString.contains("/api/v1/libraries/abc/books"))
    }

    @Test func makeURLDoesNotDoubleSlash() {
        let url = client.makeURL("/libraries")
        #expect(!url.absoluteString.contains("//api/v1"))
    }

    @Test func baseURLWithTrailingSlashIsHandledByResolver() {
        // EndpointResolver は末尾スラッシュを除去するため、makeURL は常に正常な URL を返す
        let ep = ResolvedEndpoint(baseURL: "http://127.0.0.1:9", token: "t")
        let c = APIClient(endpoint: ep)
        let url = c.makeURL("/libraries")
        #expect(url.absoluteString == "http://127.0.0.1:9/api/v1/libraries")
    }

    /// G72 B19②: `watch scan-now` は POST /libraries/{uuid}/watch/scan-now（本文なし）。
    @Test func watchScanNowRequest() {
        let req = client.makeWatchScanNowRequest(uuid: "U")
        #expect(req.httpMethod == "POST")
        #expect(req.url?.absoluteString == "http://127.0.0.1:9/api/v1/libraries/U/watch/scan-now")
        #expect(req.httpBody == nil)
    }

    /// G72 B19②: `watch import-existing` は POST /libraries/{uuid}/watch/import-existing に ImportExistingRequest。
    @Test func watchImportExistingRequest() throws {
        let req = try client.makeWatchImportExistingRequest(uuid: "U", folderID: "F1")
        #expect(req.httpMethod == "POST")
        #expect(req.url?.absoluteString == "http://127.0.0.1:9/api/v1/libraries/U/watch/import-existing")
        let body = try JSONDecoder().decode(ImportExistingRequest.self, from: try #require(req.httpBody))
        #expect(body.folderID == "F1")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    // MARK: - G76: 正規表現の検索語の符号化と 400 の本文

    /// `&`・`+`・`=`・`#`・`/` を含む検索語が、URL を復号するとそのまま戻る（`+` が空白に化けない）。
    @Test func listBooksQueryIsEncodedFully() throws {
        let q = "/a&b+c=d#e/"
        let url = client.makeListBooksURL(uuid: "U", query: q, limit: 10)
        let raw = try #require(url.query(percentEncoded: true))
        #expect(!raw.contains("+") && !raw.contains("#") && !raw.contains("/"))
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(comps.queryItems?.first(where: { $0.name == "q" })?.value == q)
        #expect(comps.queryItems?.first(where: { $0.name == "per" })?.value == "10")
        #expect(url.path() == "/api/v1/libraries/U/books")
    }

    /// 400 の本文に正規表現の code があれば `.searchQuery`、無ければ従来どおり `.http(status:)`。
    @Test func searchQueryErrorIsReadFrom400Body() throws {
        let body = try JSONEncoder().encode(SearchQueryErrorBody(message: "Bad pattern: (ab", code: "invalid_pattern"))
        guard case .searchQuery(let code, let message) = APIClient.apiError(status: 400, body: body) else {
            Issue.record("expected .searchQuery"); return
        }
        #expect(code == "invalid_pattern")
        #expect(message == "Bad pattern: (ab")

        let plain = Data(#"{"error":{"message":"bad sort"}}"#.utf8)
        guard case .http(400) = APIClient.apiError(status: 400, body: plain) else {
            Issue.record("expected .http(400)"); return
        }
        let unknown = try JSONEncoder().encode(SearchQueryErrorBody(message: "x", code: "something_else"))
        guard case .http(400) = APIClient.apiError(status: 400, body: unknown) else {
            Issue.record("expected .http(400) for an unknown code"); return
        }
        guard case .http(500) = APIClient.apiError(status: 500, body: body) else {
            Issue.record("expected .http(500)"); return
        }
        guard case .notFound = APIClient.apiError(status: 404, body: nil) else {
            Issue.record("expected .notFound"); return
        }
    }

    /// 403 の本文の code が `path_operations_disabled` なら `.refused`（サーバの文を出す）。ほかの 403 は今までどおり。
    @Test func pathOperationsRefusalIsReadFrom403Body() throws {
        let body = try JSONEncoder().encode(SearchQueryErrorBody(message: "Not allowed here", code: "path_operations_disabled"))
        guard case .refused(let code, let message) = APIClient.apiError(status: 403, body: body) else {
            Issue.record("expected .refused"); return
        }
        #expect(code == "path_operations_disabled")
        #expect(message == "Not allowed here")
        #expect(APIError.refused(code: code, message: message).description == "Not allowed here [path_operations_disabled]")

        guard case .http(403) = APIClient.apiError(status: 403, body: Data()) else {
            Issue.record("expected .http(403) without a body"); return
        }
        let other = try JSONEncoder().encode(SearchQueryErrorBody(message: "x", code: "invalid_pattern"))
        guard case .http(403) = APIClient.apiError(status: 403, body: other) else {
            Issue.record("expected .http(403) for another code"); return
        }
    }

    /// 再リンク・ゴミ箱送りの拒否の code も `.refused`（終了コード 3 の「錠の失効」と分ける）。
    @Test(arguments: ["path_not_acceptable", "trash_not_acceptable"])
    func relinkAndTrashRefusalsAreReadFrom403Body(_ code: String) throws {
        let body = try JSONEncoder().encode(SearchQueryErrorBody(message: "Refused", code: code))
        guard case .refused(let c, let message) = APIClient.apiError(status: 403, body: body) else {
            Issue.record("expected .refused for \(code)"); return
        }
        #expect(c == code)
        #expect(message == "Refused")
    }

    // MARK: - Limit refusals

    /// 上限で断った応答（400・409・413・503）は、code が知っているものなら `.refused`（サーバの文と code を出す）。
    @Test(arguments: [400, 409, 413, 503], RequestLimitCode.allCases)
    func limitRefusalIsReadFromTheBody(_ status: Int, _ limit: RequestLimitCode) throws {
        let body = try JSONEncoder().encode(SearchQueryErrorBody(message: "Refused for a reason", code: limit.rawValue))
        guard case .refused(let code, let message) = APIClient.apiError(status: status, body: body) else {
            Issue.record("expected .refused for \(status) \(limit.rawValue)"); return
        }
        #expect(code == limit.rawValue)
        #expect(message == "Refused for a reason")
    }

    /// 知らない code・code の無い本文・上限の応答でない状態は、今までどおり状態だけ。
    @Test func otherRefusalsStayPlainHTTPErrors() throws {
        let unknown = try JSONEncoder().encode(SearchQueryErrorBody(message: "x", code: "something_else"))
        let busy = try JSONEncoder().encode(SearchQueryErrorBody(message: "x", code: "busy"))
        let blank = try JSONEncoder().encode(SearchQueryErrorBody(message: "", code: "busy"))
        let cases: [(Int, Data?)] = [
            (503, unknown), (503, nil), (503, blank), (409, unknown), (409, Data()), (413, Data()),
            (429, busy), (500, busy),
        ]
        for (status, body) in cases {
            guard case .http(let got) = APIClient.apiError(status: status, body: body), got == status else {
                Issue.record("expected .http(\(status))"); continue
            }
        }
    }

    /// 断りは終了コード 2 で終わる（錠の失効の 3 と分ける）。
    @Test func limitRefusalExitsWithTwo() {
        do {
            try Me().mappingAPIErrors { throw APIError.refused(code: "busy", message: "The server is busy.") }
            Issue.record("expected an exit code")
        } catch {
            #expect((error as? ExitCode)?.rawValue == 2)
        }
        #expect(searchQueryErrorLine(code: "busy", message: "M").hasSuffix("M [busy]\n"))
    }

    // MARK: - Path segments

    static let segmentValues = ["a/b", "a&b", "a=b", "a%b", "a?b", "a#b", "日本"]

    /// The raw last path segment of a URL, still percent-encoded.
    private func lastRawSegment(_ url: URL) -> String {
        String(url.path(percentEncoded: true).split(separator: "/", omittingEmptySubsequences: false).last ?? "")
    }

    @Test(arguments: segmentValues)
    func facetFieldStaysInOneSegment(_ value: String) throws {
        let url = try client.makeFacetsURL(uuid: "U", field: value)
        let raw = lastRawSegment(url)
        #expect(url.path(percentEncoded: true) == "/api/v1/libraries/U/facets/\(raw)")
        #expect(raw.removingPercentEncoding == value)
        #expect(url.query == nil && url.fragment == nil)
    }

    @Test(arguments: segmentValues)
    func grantIDStaysInOneSegment(_ value: String) throws {
        let url = try client.makeGrantURL(id: value)
        let raw = lastRawSegment(url)
        #expect(url.path(percentEncoded: true) == "/api/v1/grants/\(raw)")
        #expect(raw.removingPercentEncoding == value)
        #expect(url.query == nil && url.fragment == nil)
    }

    @Test(arguments: segmentValues)
    func integrityStatusStaysInOneQueryValue(_ value: String) throws {
        let url = client.makeIntegrityListURL(uuid: "U", status: value)
        #expect(url.path() == "/api/v1/libraries/U/integrity/list")
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(comps.queryItems?.count == 1)
        #expect(comps.queryItems?.first(where: { $0.name == "status" })?.value == value)
        #expect(url.fragment == nil)
    }

    @Test(arguments: ["", ".", ".."])
    func emptyAndDotSegmentsAreRejected(_ value: String) {
        for build in [{ _ = try client.makeFacetsURL(uuid: "U", field: value) },
                      { _ = try client.makeGrantURL(id: value) }] {
            do {
                try build()
                Issue.record("expected an error for \(value.debugDescription)")
            } catch APIError.invalidPathSegment {
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }
    }

    @Test func invalidPathSegmentMessageIsLocalized() {
        L10nLang.$requestOverride.withValue(.en) {
            #expect(APIError.invalidPathSegment.description.hasPrefix("Error: "))
        }
        L10nLang.$requestOverride.withValue(.ja) {
            #expect(APIError.invalidPathSegment.description.hasPrefix("エラー: "))
        }
    }

    /// 標準エラーの文はサーバの文の後に ` [<code>]`（MCP が末尾の code を読む）。
    @Test func searchQueryStderrLineEndsWithCode() {
        let line = searchQueryErrorLine(code: "invalid_pattern", message: "Bad pattern: (ab")
        #expect(line.hasSuffix(" [invalid_pattern]\n"))
        #expect(line.contains("Bad pattern: (ab"))
    }
}

/// G74 §4.2: `add` の失敗の標準エラーの行。
@Suite("add の失敗の行")
struct AddFailureLinesTests {
    @Test func failuresPrintOneLinePerBookWithCode() {
        let reply = AddBooksReplyDTO(
            addedIDs: [], alreadyPresent: [], failed: ["/a.zip", "/b.app"],
            failures: [AddBookFailureDTO(path: "/a.zip", code: "file_not_found", message: "Not found."),
                       AddBookFailureDTO(path: "/b.app", code: "is_package", message: "Package.")])
        #expect(addFailureLines(reply) == "/a.zip: Not found. [file_not_found]\n/b.app: Package. [is_package]\n")
    }

    /// 古いサーバ（`failures` が無い）は今までの「失敗: …」の 1 行。
    @Test func oldServerFallsBackToThePathList() {
        let reply = AddBooksReplyDTO(addedIDs: [], alreadyPresent: [], failed: ["/a.zip", "/b.zip"])
        #expect(addFailureLines(reply) == L10n.format("失敗: %@\n", "/a.zip, /b.zip"))
    }

    @Test func noFailuresPrintsNothing() {
        #expect(addFailureLines(AddBooksReplyDTO(addedIDs: [1], alreadyPresent: [], failed: [])) == "")
    }
}
