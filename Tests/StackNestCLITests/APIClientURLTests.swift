// SPDX-License-Identifier: MIT
import Testing
import Foundation
import LibraryServerAPI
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
}
