// SPDX-License-Identifier: MIT
import Testing
import Foundation
import StackNestL10n
@testable import StackNestCLI

@Suite("EndpointResolver")
struct EndpointResolverTests {
    private func resolve(url: String? = nil, token: String? = nil, env: [String: String] = [:],
                         port: Int = 8765, defaultToken: String = "D") throws -> ResolvedEndpoint {
        try EndpointResolver.resolve(urlArg: url, tokenArg: token, env: env,
                                     defaultsPort: port, defaultsToken: defaultToken)
    }

    private func failure(url: String? = nil, token: String? = nil, env: [String: String] = [:],
                         port: Int = 8765, defaultToken: String = "D") -> EndpointResolutionError? {
        do {
            _ = try resolve(url: url, token: token, env: env, port: port, defaultToken: defaultToken)
            return nil
        } catch let e as EndpointResolutionError {
            return e
        } catch {
            Issue.record("unexpected error: \(error)")
            return nil
        }
    }

    @Test func explicitOverridesWin() throws {
        let r = try resolve(url: "http://host:9000", token: "T", port: 1)
        #expect(r.baseURL == "http://host:9000"); #expect(r.token == "T")
    }
    @Test func envUsedWhenNoArgs() throws {
        let r = try resolve(env: ["STACKNEST_URL": "http://e:1", "STACKNEST_TOKEN": "ET"], port: 1)
        #expect(r.baseURL == "http://e:1"); #expect(r.token == "ET")
    }
    @Test func fallsBackToAppDefaults() throws {
        let r = try resolve()
        #expect(r.baseURL == "http://127.0.0.1:8765"); #expect(r.token == "D")
    }
    @Test func defaultURLWithExplicitTokenUsesTheExplicitToken() throws {
        #expect(try resolve(token: "T").token == "T")
        #expect(try resolve(env: ["STACKNEST_TOKEN": "ET"]).token == "ET")
    }
    @Test func failsWhenNoTokenAvailable() {
        #expect(failure(port: 0, defaultToken: "") != nil)
        #expect(failure(port: 8765, defaultToken: "") == .missingToken)
    }
    @Test func trailingSlashIsRemoved() throws {
        #expect(try resolve(url: "http://h:1/", token: "T").baseURL == "http://h:1")
    }

    // MARK: - Explicit URL requires an explicit token

    @Test func explicitURLArgumentWithoutTokenFails() {
        #expect(failure(url: "http://h:1") == .explicitURLWithoutToken)
    }
    @Test func explicitURLFromEnvironmentWithoutTokenFails() {
        #expect(failure(env: ["STACKNEST_URL": "http://h:1"]) == .explicitURLWithoutToken)
    }
    @Test func explicitURLEqualToTheDefaultStillNeedsAToken() {
        #expect(failure(url: "http://127.0.0.1:8765") == .explicitURLWithoutToken)
        #expect(failure(env: ["STACKNEST_URL": "http://127.0.0.1:8765"]) == .explicitURLWithoutToken)
    }
    @Test(arguments: [
        (true, true), (true, false), (false, true), (false, false),
    ])
    func explicitURLWithExplicitTokenPasses(urlFromArgument: Bool, tokenFromArgument: Bool) throws {
        var env: [String: String] = [:]
        if !urlFromArgument { env["STACKNEST_URL"] = "http://h:1" }
        if !tokenFromArgument { env["STACKNEST_TOKEN"] = "T" }
        let r = try resolve(url: urlFromArgument ? "http://h:1" : nil,
                            token: tokenFromArgument ? "T" : nil, env: env)
        #expect(r.baseURL == "http://h:1")
        #expect(r.token == "T")
    }

    // MARK: - Malformed URLs

    static let malformedURLs = [
        "http://[", "http://ho st:1", "127.0.0.1:1", "localhost:8080", "abc", "ftp://127.0.0.1:1",
        "http://", "http://:8080", "http://h:1/?a=b", "http://h:1/#x",
    ]
    static let wellFormedURLs = [
        "http://127.0.0.1:1", "http://127.0.0.1:1/", "HTTP://h:1", "http://[::1]:8080/", "https://host.example/path/",
    ]

    @Test(arguments: malformedURLs)
    func malformedURLFails(_ url: String) {
        #expect(failure(url: url, token: "T") == .invalidURL)
        #expect(failure(env: ["STACKNEST_URL": url, "STACKNEST_TOKEN": "ET"]) == .invalidURL)
    }

    /// The URL is reported before a missing token.
    @Test(arguments: malformedURLs)
    func malformedURLIsReportedBeforeAMissingToken(_ url: String) {
        #expect(failure(url: url) == .invalidURL)
        #expect(failure(env: ["STACKNEST_URL": url]) == .invalidURL)
    }

    @Test(arguments: wellFormedURLs)
    func wellFormedURLPassesAndBuildsRequestURLs(_ url: String) throws {
        let expected = url.hasSuffix("/") ? String(url.dropLast()) : url
        for r in [try resolve(url: url, token: "T"),
                  try resolve(env: ["STACKNEST_URL": url, "STACKNEST_TOKEN": "ET"])] {
            #expect(r.baseURL == expected)
            #expect(APIClient(endpoint: r).makeURL("/libraries").absoluteString == expected + "/api/v1/libraries")
        }
    }

    /// The whole text is fixed, so it can't contain the given URL.
    @Test func malformedURLMessageIsFixedText() {
        L10nLang.$requestOverride.withValue(.ja) {
            #expect(endpointResolutionErrorText(.invalidURL) == "エラー: 接続先（--url・STACKNEST_URL）が正しくありません。http:// か https:// で始まる URL を指定してください（例: http://127.0.0.1:8080）。\n")
        }
        L10nLang.$requestOverride.withValue(.en) {
            #expect(endpointResolutionErrorText(.invalidURL) == "Error: The server (--url or STACKNEST_URL) isn't valid. Specify a URL that starts with http:// or https:// (e.g. http://127.0.0.1:8080).\n")
        }
    }

    // MARK: - The environment token goes with the environment URL

    @Test func urlArgumentDoesNotTakeTheTokenOfAnotherEnvironmentURL() {
        let env = ["STACKNEST_URL": "http://home:8443", "STACKNEST_TOKEN": "ET"]
        #expect(failure(url: "http://other:8080", env: env) == .explicitURLWithoutToken)
    }
    @Test func urlArgumentEqualToTheEnvironmentURLUsesTheEnvironmentToken() throws {
        let env = ["STACKNEST_URL": "http://home:8443", "STACKNEST_TOKEN": "ET"]
        #expect(try resolve(url: "http://home:8443", env: env).token == "ET")
        #expect(try resolve(url: "http://home:8443/", env: env).token == "ET")
    }
    @Test func urlArgumentWithTokenArgumentIgnoresTheEnvironmentURL() throws {
        let env = ["STACKNEST_URL": "http://home:8443", "STACKNEST_TOKEN": "ET"]
        let r = try resolve(url: "http://other:8080", token: "T", env: env)
        #expect(r.baseURL == "http://other:8080")
        #expect(r.token == "T")
    }
    @Test func urlArgumentUsesTheEnvironmentTokenWhenTheEnvironmentURLIsEmpty() throws {
        let env = ["STACKNEST_URL": "", "STACKNEST_TOKEN": "ET"]
        #expect(try resolve(url: "http://other:8080", env: env).token == "ET")
    }

    // MARK: - Empty strings count as unset

    @Test func emptyValuesAreTreatedAsUnset() throws {
        let r = try resolve(url: "", token: "", env: ["STACKNEST_URL": "", "STACKNEST_TOKEN": ""])
        #expect(r.baseURL == "http://127.0.0.1:8765")
        #expect(r.token == "D")
    }
    @Test func emptyURLArgumentFallsThroughToTheEnvironment() {
        #expect(failure(url: "", env: ["STACKNEST_URL": "http://h:1"]) == .explicitURLWithoutToken)
    }
    @Test func emptyTokenArgumentFallsThroughToTheEnvironment() throws {
        let r = try resolve(url: "http://h:1", token: "", env: ["STACKNEST_TOKEN": "ET"])
        #expect(r.token == "ET")
    }
    @Test func emptyTokenWithExplicitURLFails() {
        #expect(failure(url: "http://h:1", token: "", env: ["STACKNEST_TOKEN": ""]) == .explicitURLWithoutToken)
    }

    // MARK: - Library token

    @Test func libraryTokenReadFromEnv() throws {
        let r = try resolve(url: "http://h:1", token: "T", env: ["STACKNEST_LIBRARY_TOKEN": "LT"], port: 0, defaultToken: "")
        #expect(r.libraryToken == "LT")
    }
    @Test func libraryTokenEmptyWhenAbsent() throws {
        let r = try resolve(url: "http://h:1", token: "T", port: 0, defaultToken: "")
        #expect(r.libraryToken == "")
    }

    // MARK: - Messages

    @Test func explicitURLErrorMessageIsLocalized() {
        L10nLang.$requestOverride.withValue(.ja) {
            #expect(endpointResolutionErrorText(.explicitURLWithoutToken).contains("STACKNEST_TOKEN"))
            #expect(endpointResolutionErrorText(.explicitURLWithoutToken).contains("トークン"))
        }
        L10nLang.$requestOverride.withValue(.en) {
            let text = endpointResolutionErrorText(.explicitURLWithoutToken)
            #expect(text.hasPrefix("Error: "))
            #expect(text.contains("STACKNEST_TOKEN"))
            #expect(text != endpointResolutionErrorText(.missingToken))
        }
    }

    /// 接続先が無いとき・つながらないときは、設定の場所と名前を案内する。
    @Test func missingEndpointMessageNamesTheSetting() {
        L10nLang.$requestOverride.withValue(.ja) {
            for error in [EndpointResolutionError.missingURL, .missingToken] {
                #expect(endpointResolutionErrorText(error) == "エラー: 接続先を解決できませんでした。\nStackNest の 設定 ▸ 一般 で「ローカルコントロールを許可（127.0.0.1）」を ON にしてください。\n--url / --token で明示指定することもできます。\n")
            }
        }
        L10nLang.$requestOverride.withValue(.en) {
            for error in [EndpointResolutionError.missingURL, .missingToken] {
                #expect(endpointResolutionErrorText(error) == "Error: Could not resolve the server endpoint.\nIn StackNest, turn on “Allow Local Control (127.0.0.1)” under Settings ▸ General.\nYou can also specify --url / --token explicitly.\n")
            }
        }
    }

    @Test func authenticationFailedMessageNamesTheSetting() {
        L10nLang.$requestOverride.withValue(.ja) {
            #expect(authenticationFailedText() == "エラー: 認証に失敗しました（HTTP 401）。設定 ▸ 一般 ▸ ローカルコントロール で「ローカルコントロールを許可（127.0.0.1）」が ON か確かめ、トークンを確認してください（必要なら「再生成」。または --token で指定）。\n")
        }
        L10nLang.$requestOverride.withValue(.en) {
            #expect(authenticationFailedText() == "Error: Authentication failed (HTTP 401). Under Settings ▸ General ▸ Local Control, make sure “Allow Local Control (127.0.0.1)” is on, then check your token (Regenerate it if needed, or pass --token).\n")
        }
    }

    @Test func unreachableServerMessageNamesTheSetting() {
        L10nLang.$requestOverride.withValue(.ja) {
            #expect(serverUnreachableText() == "エラー: サーバに接続できません。\nStackNest を起動し、設定 ▸ 一般 で「ローカルコントロールを許可（127.0.0.1）」を ON にしてください（または --url / --token）。\n")
        }
        L10nLang.$requestOverride.withValue(.en) {
            #expect(serverUnreachableText() == "Error: Could not connect to the server.\nMake sure StackNest is running, and turn on “Allow Local Control (127.0.0.1)” under Settings ▸ General (or pass --url / --token).\n")
        }
    }
}
