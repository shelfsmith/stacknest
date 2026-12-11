// SPDX-License-Identifier: MIT
import HTTPTypes
import Hummingbird

/// authority（`Host`）が許した集合のどれかと完全に一致するか。大文字小文字は問わない。
/// nil・空・`@` を含むもの・ホストの末尾が点のものは一致としない。
/// 集合の側は `ホスト:ポート` の形で持つ（ポートの省略は別の authority として扱う）。
func isAllowedAuthority(_ authority: String?, allowed: Set<String>) -> Bool {
    guard let authority, !authority.isEmpty, !authority.contains("@") else { return false }
    guard let parts = splitAuthority(authority), !parts.host.hasSuffix(".") else { return false }
    let lowered = authority.lowercased()
    return allowed.contains { $0.lowercased() == lowered }
}

/// `Origin` のホストとポートが、要求の authority と同じか。スキームは比べない（サーバからは常に http）。
/// 大文字小文字は問わず、ポートの省略は 80 とみなしてそろえる。`null`・読めない値・authority が無いときは false。
func isSameOriginWrite(origin: String, authority: String?) -> Bool {
    guard let authority, let target = normalizedHostPort(authority) else { return false }
    let value = origin.lowercased()
    guard let schemeEnd = value.range(of: "://") else { return false }
    let scheme = value[..<schemeEnd.lowerBound]
    guard !scheme.isEmpty, scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }) else { return false }
    let rest = String(value[schemeEnd.upperBound...])
    guard !rest.contains(where: { "/?#@ ,".contains($0) }), let source = normalizedHostPort(rest) else { return false }
    return source == target
}

/// `ホスト[:ポート]` をホストとポートに分ける（IPv6 は `[...]` で囲んだ形）。ポートが無ければ nil。
/// 形が読めなければ nil を返す。
private func splitAuthority(_ value: String) -> (host: String, port: String?)? {
    if value.hasPrefix("[") {
        guard let close = value.firstIndex(of: "]") else { return nil }
        let host = String(value[...close])
        let after = value[value.index(after: close)...]
        if after.isEmpty { return (host, nil) }
        guard after.hasPrefix(":") else { return nil }
        return validPort(after.dropFirst()).map { (host, $0) }
    }
    let pieces = value.split(separator: ":", omittingEmptySubsequences: false)
    switch pieces.count {
    case 1: return pieces[0].isEmpty ? nil : (String(pieces[0]), nil)
    case 2:
        guard !pieces[0].isEmpty, let port = validPort(pieces[1]) else { return nil }
        return (String(pieces[0]), port)
    default: return nil
    }
}

private func validPort(_ value: Substring) -> String? {
    guard !value.isEmpty, value.count <= 5, value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber),
          let number = Int(value), number <= 65535 else { return nil }
    return String(number)
}

/// 比べるための `ホスト:ポート`（小文字・ポートの省略は 80）。
private func normalizedHostPort(_ value: String) -> String? {
    guard let parts = splitAuthority(value.lowercased()) else { return nil }
    return "\(parts.host):\(parts.port ?? "80")"
}

/// 口の門。`SecurityHeadersMiddleware` の次、ほかのどの道よりも前に登録する
/// （`router.add(middleware:)` は後から登録した道にしか効かない）。断るときは 403 を投げる。
///
/// - `allowedAuthorities` がある口（127.0.0.1 の口）: authority が集合に無い・`Origin` がある・
///   `Sec-Fetch-Site` が `same-origin`・`none` 以外のときに断る。
/// - 無い口（共有の口）: GET・HEAD 以外で、`Origin` のホストとポートが authority と違うときに断る。
struct EndpointGateMiddleware: RouterMiddleware {
    typealias Context = LibraryRequestContext

    let allowedAuthorities: Set<String>?

    static let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!
    private static let allowedFetchSites: Set<String> = ["same-origin", "none"]

    init(allowedAuthorities: Set<String>?) {
        self.allowedAuthorities = allowedAuthorities
    }

    func handle(
        _ request: Request, context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        try check(request)
        return try await next(request, context)
    }

    func check(_ request: Request) throws {
        let authority = request.head.authority
        if let allowedAuthorities {
            guard isAllowedAuthority(authority, allowed: allowedAuthorities) else { throw HTTPError(.forbidden) }
            guard request.headers[.origin] == nil else { throw HTTPError(.forbidden) }
            for site in request.headers[values: Self.secFetchSite]
            where !Self.allowedFetchSites.contains(site.lowercased()) {
                throw HTTPError(.forbidden)
            }
            return
        }
        guard request.method != .get, request.method != .head else { return }
        for origin in request.headers[values: .origin] where !isSameOriginWrite(origin: origin, authority: authority) {
            throw HTTPError(.forbidden)
        }
    }
}
