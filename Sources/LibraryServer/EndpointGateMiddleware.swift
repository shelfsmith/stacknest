// SPDX-License-Identifier: MIT
import AppCore
import Darwin
import HTTPTypes
import Hummingbird
import NIOCore

/// authority（`Host`）が許した集合のどれかと完全に一致するか。大文字小文字は問わない。
/// nil・空・`@` を含むもの・ホストの末尾が点のものは一致としない。
/// 集合の側は `ホスト:ポート` の形で持つ（ポートの省略は別の authority として扱う）。
func isAllowedAuthority(_ authority: String?, allowed: Set<String>) -> Bool {
    guard let authority, !authority.isEmpty, !authority.contains("@") else { return false }
    guard let parts = splitAuthority(authority), !parts.host.hasSuffix(".") else { return false }
    let lowered = authority.lowercased()
    return allowed.contains { $0.lowercased() == lowered }
}

/// 共有の口が受ける authority（`Host`）か。ホストの部分が次のどれかなら true（ポートは見ない）:
/// - `[…]` で囲んだ IPv6（`%25` または `%` から後の区域 ID を除いた中身を `inet_pton(AF_INET6)` で読めるもの）
/// - IPv4 の 4 つ組（`inet_pton(AF_INET)` で読めるもの）
/// - `localhost`
/// - `names`（小文字の名前の集合）にある名前
/// 大文字小文字は問わない（ASCII だけを小文字にそろえ、ASCII でない文字を含むホストは false）。
/// nil・空・`@` を含むもの・形が読めないもの・ホストの末尾が点のものは false。
func isAllowedSharedHost(_ authority: String?, names: Set<String>) -> Bool {
    guard let authority, !authority.isEmpty, !authority.contains("@"),
          let parts = splitAuthority(authority) else { return false }
    let host = parts.host
    guard !host.hasSuffix("."), host.allSatisfy(\.isASCII) else { return false }
    if host.hasPrefix("[") {
        guard host.hasSuffix("]") else { return false }
        let inner = host.dropFirst().dropLast()
        let address = inner.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? inner
        var v6 = in6_addr()
        return inet_pton(AF_INET6, String(address), &v6) == 1
    }
    var v4 = in_addr()
    if inet_pton(AF_INET, host, &v4) == 1 { return true }
    let lowered = asciiLowercased(host)
    return lowered == "localhost" || names.contains(lowered)
}

/// ASCII の大文字だけを小文字にする（ほかの文字はそのまま）。
func asciiLowercased(_ value: String) -> String {
    String(decoding: value.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF8.self)
}

/// `Origin` のホストとポートが、要求の authority と同じか。`Origin` のスキームは `http` と `https` だけを受ける。
/// 大文字小文字は問わない。`Origin` のポートの省略は `http` なら 80・`https` なら 443、
/// authority（`Host`）のポートの省略は 80 とみなしてそろえる（サーバ自身は http で話す）。
/// `null`・読めない値・ほかのスキーム・authority が無いときは false。
func isSameOriginWrite(origin: String, authority: String?) -> Bool {
    guard let authority, let target = normalizedHostPort(authority) else { return false }
    let value = origin.lowercased()
    guard let schemeEnd = value.range(of: "://") else { return false }
    let defaultPort: String
    switch value[..<schemeEnd.lowerBound] {
    case "http": defaultPort = "80"
    case "https": defaultPort = "443"
    default: return false
    }
    let rest = String(value[schemeEnd.upperBound...])
    guard !rest.contains(where: { "/?#@ ,".contains($0) }),
          let source = normalizedHostPort(rest, defaultPort: defaultPort) else { return false }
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

/// 比べるための `ホスト:ポート`（小文字・ポートの省略は `defaultPort`）。
private func normalizedHostPort(_ value: String, defaultPort: String = "80") -> String? {
    guard let parts = splitAuthority(value.lowercased()) else { return nil }
    return "\(parts.host):\(parts.port ?? defaultPort)"
}

/// この Mac の Tailscale のアドレスと、それを持つインターフェースの名前（`getifaddrs` から得たもの）。
public struct TailscaleLocalAddress: Sendable, Equatable {
    /// 数値表記のアドレス（`100.x.y.z`・`fd7a:115c:a1e0:…`）。
    public let ip: String
    /// インターフェースの名前（`utun4` など）。
    public let interface: String

    public init(ip: String, interface: String) {
        self.ip = ip
        self.interface = interface
    }
}

/// 「Tailscale からの接続だけ受ける」ときに通す相手か。次のどちらかのときだけ true:
/// - 相手が Tailscale の範囲にあり、受けた側のアドレスが `localTailscale`（この Mac の Tailscale のアドレス）のどれかで、
///   かつ、相手が `localTailscale` のどれか（この Mac の中から Tailscale のアドレスへつないだ）であるか、
///   `routeInterface(相手)`（相手へ返す経路のインターフェース）が受けた側の項目の `interface` と同じ
/// - 相手も受けた側も loopback（`127.0.0.0/8`・`::1`）
/// `::ffff:` で表した IPv4 は IPv4 にそろえてから比べる（`routeInterface` にもそろえたバイト列を渡す）。ポートは見ない。
/// どちらかのアドレスが無い・IP でないとき、`routeInterface` が nil を返すときは false。
/// `routeInterface` を呼ぶのは、ほかの条件をすべて満たし、相手がこの Mac のアドレスでないときだけ（多くても 1 回）。
/// `localTailscale` は `getifaddrs` から得た数値表記だけを渡す（読めない項目は無視する）。
func isAllowedPeer(remote: SocketAddress?, local: SocketAddress?, localTailscale: [TailscaleLocalAddress],
                   routeInterface: ([UInt8]) -> String?) -> Bool {
    guard let remote = remote.flatMap(canonicalBytes), let local = local.flatMap(canonicalBytes) else { return false }
    if isLoopback(remote) { return isLoopback(local) }
    guard TailscaleAddress.contains(bytes: remote) else { return false }
    let known = localTailscale.compactMap { entry in
        TailscaleAddress.parse(entry.ip).map { (bytes: TailscaleAddress.canonical($0), interface: entry.interface) }
    }
    let receiving = known.filter { $0.bytes == local }
    guard !receiving.isEmpty else { return false }
    if known.contains(where: { $0.bytes == remote }) { return true }
    guard let route = routeInterface(remote), !route.isEmpty else { return false }
    return receiving.contains { $0.interface == route }
}

/// ソケットのアドレスのバイト列（IPv4 は 4・IPv6 は 16。`::ffff:` の IPv4 は 4 にそろえる）。IP でなければ nil。
private func canonicalBytes(_ address: SocketAddress) -> [UInt8]? {
    switch address {
    case .v4(let v4):
        return withUnsafeBytes(of: v4.address.sin_addr) { Array($0) }
    case .v6(let v6):
        return TailscaleAddress.canonical(withUnsafeBytes(of: v6.address.sin6_addr) { Array($0) })
    default:
        return nil
    }
}

/// `canonicalBytes` の形で loopback か（`127.0.0.0/8`・`::1`）。
private func isLoopback(_ bytes: [UInt8]) -> Bool {
    switch bytes.count {
    case 4: return bytes[0] == 127
    case 16: return bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
    default: return false
    }
}

/// 口の門。`SecurityHeadersMiddleware` の次、ほかのどの道よりも前に登録する
/// （`router.add(middleware:)` は後から登録した道にしか効かない）。断るときは 403 を投げる。
///
/// - `allowedAuthorities` がある口（127.0.0.1 の口）: authority が集合に無い・`Origin` がある・
///   `Sec-Fetch-Site` が `same-origin`・`none` 以外のときに断る。
/// - 無い口（共有の口）: `sharedHostNames` があれば、道・メソッドを問わず `isAllowedSharedHost` が false の要求を断る
///   （閉包は要求のたびに 1 回呼ぶ。返す集合が変われば次の要求から効く）。そのうえで、GET・HEAD 以外で、
///   `Origin` のホストとポートが authority と違うときに断る。
/// - `tailscaleOnlyPeers` が配列を返すとき（「Tailscale からの接続だけ受ける」が ON）: 道・メソッドを問わず、
///   `isAllowedPeer` が false の要求を断る。閉包は要求のたびに 1 回呼ぶ（設定の切り替えと Tailscale の接続の変化が
///   次の要求から効く）。返りの経路は `routeInterface`（既定は経路表を引く `RouteLookup`）で引き、新しく引いて通した
///   結果だけを `RouteInterfaceCache` に 5 秒覚える（覚えた値で通しても期限は延ばさない）。覚えた値で断ることに
///   なったら、その値を捨てて引き直してから決める。断った結果は覚えない。
struct EndpointGateMiddleware: RouterMiddleware {
    typealias Context = LibraryRequestContext

    let allowedAuthorities: Set<String>?
    let tailscaleOnlyPeers: (@Sendable () -> [TailscaleLocalAddress]?)?
    let sharedHostNames: (@Sendable () -> Set<String>)?
    let routeCache: RouteInterfaceCache

    static let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!
    private static let allowedFetchSites: Set<String> = ["same-origin", "none"]

    init(allowedAuthorities: Set<String>?, tailscaleOnlyPeers: (@Sendable () -> [TailscaleLocalAddress]?)? = nil,
         sharedHostNames: (@Sendable () -> Set<String>)? = nil,
         routeInterface: @escaping @Sendable ([UInt8]) -> String? = {
             RouteLookup.outgoingInterface(forAddressBytes: $0)
         },
         routeClock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.allowedAuthorities = allowedAuthorities
        self.tailscaleOnlyPeers = tailscaleOnlyPeers
        self.sharedHostNames = sharedHostNames
        self.routeCache = RouteInterfaceCache(now: routeClock, lookup: routeInterface)
    }

    func handle(
        _ request: Request, context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        try checkPeer(context)
        try check(request)
        return try await next(request, context)
    }

    func checkPeer(_ context: Context) throws {
        guard let localTailscale = tailscaleOnlyPeers?() else { return }
        var staleBytes: [UInt8]?
        var looked: (bytes: [UInt8], interface: String)?
        func evaluate(useCache: Bool) -> Bool {
            isAllowedPeer(remote: context.remoteAddress, local: context.localAddress,
                          localTailscale: localTailscale) { bytes in
                if useCache, let hit = routeCache.cached(bytes) {
                    staleBytes = bytes
                    return hit
                }
                let interface = routeCache.lookUp(bytes)
                looked = interface.map { (bytes, $0) }
                return interface
            }
        }
        var allowed = evaluate(useCache: true)
        if !allowed, let staleBytes {
            // The remembered interface no longer matches: drop it and decide with a fresh lookup.
            routeCache.forget(staleBytes)
            allowed = evaluate(useCache: false)
        }
        // Only freshly looked-up results are remembered, so an entry is never extended past its lifetime.
        if allowed, let looked {
            routeCache.remember(looked.interface, for: looked.bytes)
        }
        guard allowed else { throw HTTPError(.forbidden) }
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
        if let names = sharedHostNames?() {
            guard isAllowedSharedHost(authority, names: names) else { throw HTTPError(.forbidden) }
        }
        guard request.method != .get, request.method != .head else { return }
        for origin in request.headers[values: .origin] where !isSameOriginWrite(origin: origin, authority: authority) {
            throw HTTPError(.forbidden)
        }
    }
}
