// SPDX-License-Identifier: MIT
import Foundation

public struct ResolvedEndpoint: Equatable {
    public let baseURL: String   // 末尾スラッシュ無し
    public let token: String
    public let libraryToken: String   // ロック庫アクセス用（無ければ空文字列）
    public init(baseURL: String, token: String, libraryToken: String = "") {
        self.baseURL = baseURL
        self.token = token
        self.libraryToken = libraryToken
    }
}

/// 接続先を解決できなかった理由。
public enum EndpointResolutionError: Error, Equatable {
    /// 接続先が無い（アプリの既定のポートも無い）。
    case missingURL
    /// トークンが無い（明示も、アプリの既定も無い）。
    case missingToken
    /// 接続先を --url・STACKNEST_URL で明示したのに、トークンを明示していない。
    case explicitURLWithoutToken
    /// 明示した接続先が、`http`・`https` の URL として使えない。
    case invalidURL
}

/// 接続先解決: --url/--token > 環境変数 > アプリ既定(127.0.0.1:port + token)。空の文字列は未指定として扱う。
/// 接続先を --url・STACKNEST_URL で明示したときは、トークンも --token・STACKNEST_TOKEN で明示しなければならない
/// （アプリの既定のトークンは、接続先もアプリの既定のときだけ使う。明示の URL が既定と同じ文字列でも同じ）。
/// --url を指定したとき、STACKNEST_TOKEN を使うのは STACKNEST_URL が未指定か --url と同じとき（末尾の / は除いて比べる）だけ。
/// 明示した接続先が使えない URL なら、トークンの有無より先に `.invalidURL` を投げる。
/// ライブラリトークン（ロック庫用）は env STACKNEST_LIBRARY_TOKEN から読む（argv/履歴に残さない）。
public enum EndpointResolver {
    public static func resolve(urlArg: String?, tokenArg: String?,
                               env: [String: String],
                               defaultsPort: Int, defaultsToken: String) throws -> ResolvedEndpoint {
        func given(_ value: String?) -> String? { (value?.isEmpty ?? true) ? nil : value }
        func trimmed(_ url: String) -> String { url.hasSuffix("/") ? String(url.dropLast()) : url }
        let explicitURL = given(urlArg) ?? given(env["STACKNEST_URL"])
        // STACKNEST_TOKEN goes with STACKNEST_URL: with --url, it is used only when STACKNEST_URL is unset or the same.
        let envTokenApplies: Bool = {
            guard let urlArg = given(urlArg), let envURL = given(env["STACKNEST_URL"]) else { return true }
            return trimmed(urlArg) == trimmed(envURL)
        }()
        let explicitToken = given(tokenArg) ?? (envTokenApplies ? given(env["STACKNEST_TOKEN"]) : nil)
        let url: String
        let token: String
        if let explicitURL {
            guard isUsable(baseURL: trimmed(explicitURL)) else { throw EndpointResolutionError.invalidURL }
            guard let explicitToken else { throw EndpointResolutionError.explicitURLWithoutToken }
            url = explicitURL
            token = explicitToken
        } else {
            guard defaultsPort > 0 else { throw EndpointResolutionError.missingURL }
            guard let t = explicitToken ?? given(defaultsToken) else { throw EndpointResolutionError.missingToken }
            url = "http://127.0.0.1:\(defaultsPort)"
            token = t
        }
        let libraryToken = env["STACKNEST_LIBRARY_TOKEN"] ?? ""
        return ResolvedEndpoint(
            baseURL: trimmed(url),
            token: token, libraryToken: libraryToken)
    }

    /// 末尾の / を落とした接続先が使えるか: http・https で、ホストがあり、`?`・`#` が無く、API のパスを足しても URL になる。
    private static func isUsable(baseURL: String) -> Bool {
        guard !baseURL.contains("?"), !baseURL.contains("#"),
              let url = URL(string: baseURL),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty else { return false }
        return URL(string: baseURL + "/api/v1/x") != nil
    }
}
