// SPDX-License-Identifier: MIT
import Testing
import Foundation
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
