// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import StackNestCLI

/// CLI が手元の口へ送る要求の形。127.0.0.1 の口の門（Host・Origin・Sec-Fetch-Site）を通る形であることを固定する
/// （同じ形の要求が門を通ることは `LibraryServerTests` の `EndpointGateTests` が確かめる）。
@Suite("CLI request shape for the local endpoint")
struct LocalRequestShapeTests {
    /// アプリの既定から解決した接続先（`EndpointResolver` が組む形そのもの）。
    private func client() throws -> APIClient {
        let endpoint = try EndpointResolver.resolve(urlArg: nil, tokenArg: nil, env: [:],
                                                    defaultsPort: 51234, defaultsToken: "CLI")
        return APIClient(endpoint: endpoint)
    }

    @Test func readRequestShape() throws {
        let req = try client().makeRequestForTesting(path: "/libraries")
        #expect(req.url?.host == "127.0.0.1")
        #expect(req.url?.port == 51234)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer CLI")
        #expect(req.value(forHTTPHeaderField: "Origin") == nil)
        #expect(req.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil)
        #expect(req.value(forHTTPHeaderField: "Content-Type") == nil)
    }

    @Test func writeRequestShape() throws {
        let req = try client().makeRequestForTesting(path: "/libraries/x/books", method: "POST",
                                                     body: Data(#"{"paths":[]}"#.utf8))
        #expect(req.url?.host == "127.0.0.1")
        #expect(req.url?.port == 51234)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer CLI")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(req.value(forHTTPHeaderField: "Origin") == nil)
        #expect(req.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil)
    }
}
