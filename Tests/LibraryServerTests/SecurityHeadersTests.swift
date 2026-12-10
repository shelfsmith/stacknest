// SPDX-License-Identifier: MIT
import Testing
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
@testable import LibraryServer

/// すべての応答（静的ファイル・API・エラー）に保護のヘッダが付くこと。
@Suite("Security headers")
struct SecurityHeadersTests {
    private static let referrerPolicy = HTTPField.Name("Referrer-Policy")!
    private static let frameOptions = HTTPField.Name("X-Frame-Options")!

    private func makeApp(apiOnly: Bool = false) -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "tk", apiOnly: apiOnly),
            dataSource: StaticLibraryDataSource(libraries: [])
        ).buildApplication()
    }

    /// 4 つの共通ヘッダと、期待する CSP があることを確かめる。
    private func expectHeaders(
        _ headers: HTTPFields, csp: String, _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(headers[.xContentTypeOptions] == "nosniff", "\(label)", sourceLocation: sourceLocation)
        #expect(headers[Self.referrerPolicy] == "no-referrer", "\(label)", sourceLocation: sourceLocation)
        #expect(headers[Self.frameOptions] == "DENY", "\(label)", sourceLocation: sourceLocation)
        #expect(headers[.crossOriginResourcePolicy] == "same-origin", "\(label)", sourceLocation: sourceLocation)
        #expect(headers[.contentSecurityPolicy] == csp, "\(label)", sourceLocation: sourceLocation)
    }

    @Test func staticAssetsCarryHeaders() async throws {
        try await makeApp().test(.router) { client in
            for uri in ["/", "/app.js", "/style.css"] {
                try await client.execute(uri: uri, method: .get) { response in
                    #expect(response.status == .ok, "\(uri)")
                    expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, uri)
                }
            }
        }
    }

    @Test func errorResponsesCarryHeaders() async throws {
        try await makeApp().test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries", method: .get) { response in
                #expect(response.status == .unauthorized)
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "401")
            }
            try await client.execute(
                uri: "/api/v1/nope", method: .get, headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .notFound)
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "404 route")
            }
            try await client.execute(
                uri: "/api/v1/libraries/00000000-0000-0000-0000-000000000000/books",
                method: .get, headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .notFound)
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "404 library")
            }
        }
    }

    /// 状態と code を持つエラー（`CodedErrorResponse`）と、それ以外のエラー（500）にも付く。
    @Test func codedAndUnexpectedErrorsCarryHeaders() async throws {
        struct Unexpected: Error {}
        let router = Router()
        router.add(middleware: SecurityHeadersMiddleware(relaxedPaths: ["/docs"]))
        router.get("coded") { _, _ -> String in throw LibraryServerCore.pathOperationsDisabled() }
        router.get("other") { _, _ -> String in throw Unexpected() }
        try await Application(router: router).test(.router) { client in
            try await client.execute(uri: "/coded", method: .get) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "coded")
            }
            try await client.execute(uri: "/other", method: .get) { response in
                #expect(response.status == .internalServerError)
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "500")
            }
        }
    }

    @Test func successfulAPICarriesHeaders() async throws {
        try await makeApp().test(.router) { client in
            try await client.execute(
                uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "/me")
            }
            try await client.execute(uri: "/api/v1/server/info", method: .get) { response in
                #expect(response.status == .ok)
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "/server/info")
            }
        }
    }

    @Test func docsUsesRelaxedPolicy() async throws {
        try await makeApp().test(.router) { client in
            try await client.execute(uri: "/docs", method: .get) { response in
                #expect(response.status == .ok)
                expectHeaders(response.headers, csp: SecurityHeaders.docsContentSecurityPolicy, "/docs")
            }
            try await client.execute(uri: "/", method: .get) { response in
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "/ shared")
            }
        }
        try await makeApp(apiOnly: true).test(.router) { client in
            try await client.execute(uri: "/", method: .get) { response in
                #expect(response.status == .ok)
                expectHeaders(response.headers, csp: SecurityHeaders.docsContentSecurityPolicy, "/ apiOnly")
            }
            try await client.execute(uri: "/docs", method: .get) { response in
                expectHeaders(response.headers, csp: SecurityHeaders.docsContentSecurityPolicy, "/docs apiOnly")
            }
        }
    }

    /// 末尾に / を付けた `/docs/` も同じ API の説明を返すので、同じ CSP にする（Redoc の worker が動くように）。
    @Test func docsWithTrailingSlashUsesRelaxedPolicy() async throws {
        for apiOnly in [false, true] {
            try await makeApp(apiOnly: apiOnly).test(.router) { client in
                try await client.execute(uri: "/docs/", method: .get) { response in
                    #expect(response.status == .ok)
                    expectHeaders(response.headers, csp: SecurityHeaders.docsContentSecurityPolicy, "/docs/ apiOnly=\(apiOnly)")
                }
                // 名前が近いだけの道は Web の CSP のまま。
                for path in ["/docs/x", "/docsX/", "/Docs/", "/app.js/"] {
                    try await client.execute(uri: path, method: .get) { response in
                        expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "\(path) apiOnly=\(apiOnly)")
                    }
                }
            }
        }
        // 共有の口の `//` は `/`（Web の画面）と同じなので Web の CSP。
        try await makeApp().test(.router) { client in
            try await client.execute(uri: "//", method: .get) { response in
                expectHeaders(response.headers, csp: SecurityHeaders.webContentSecurityPolicy, "// shared")
            }
        }
    }

    /// 末尾の / を外す処理の境目（`/` は残す・空はそのまま）。
    @Test func trailingSlashTrimmingKeepsRootAndEmpty() {
        let cases: [(String, String)] = [
            ("", ""), ("/", "/"), ("//", "/"), ("/docs", "/docs"), ("/docs/", "/docs"),
            ("/docs//", "/docs"), ("//docs", "//docs"), ("/docs/x/", "/docs/x"), ("/ドキュメント/", "/ドキュメント"),
        ]
        for (input, expected) in cases {
            #expect(SecurityHeaders.trimmingTrailingSlashes(input) == expected, "\(input)")
        }
    }

    /// 長い道でも、外す処理は道の長さに比例する時間で終わる。
    @Test func trailingSlashTrimmingIsLinear() {
        let path = "/docs" + String(repeating: "/", count: 80_000)
        let clock = ContinuousClock()
        var result = ""
        let elapsed = clock.measure { result = SecurityHeaders.trimmingTrailingSlashes(path) }
        #expect(result == "/docs")
        #expect(elapsed < .seconds(1), "\(elapsed)")
    }

    /// `nosniff` の下で読まれるよう、スクリプトとスタイルが正しい型で返る。
    @Test func scriptAndStyleTypes() async throws {
        let expectations: [(String, String)] = [
            ("/app.js", "javascript"),
            ("/vendor/foliate-js/view.js", "javascript"),
            ("/vendor/foliate-js/vendor/zip.js", "javascript"),
            ("/style.css", "text/css"),
            ("/manifest.json", "json"),
        ]
        try await makeApp().test(.router) { client in
            for (uri, fragment) in expectations {
                try await client.execute(uri: uri, method: .get) { response in
                    #expect(response.status == .ok, "\(uri)")
                    let type = response.headers[.contentType] ?? ""
                    #expect(type.contains(fragment), "\(uri): \(type)")
                }
            }
        }
    }

    @Test func webPolicyBlocksInlineScripts() {
        let policy = SecurityHeaders.webContentSecurityPolicy
        #expect(policy.contains("script-src 'self'"))
        #expect(policy.contains("frame-ancestors 'self'"))
        let scriptSrc = policy.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("script-src ") }
        #expect(scriptSrc != nil)
        #expect(scriptSrc?.contains("'unsafe-inline'") == false)
    }
}
