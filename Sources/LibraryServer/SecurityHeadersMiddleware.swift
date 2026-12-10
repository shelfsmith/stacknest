// SPDX-License-Identifier: MIT
import HTTPTypes
import Hummingbird

/// すべての応答に付ける保護のヘッダ。CSP の全文はここ 1 か所だけに置く（`<meta>` の CSP は使わない）。
enum SecurityHeaders {
    /// Web クライアントと API の応答の CSP。
    /// `frame-ancestors` は `'self'`: EPUB の章は blob: の iframe で読み、WebKit は `'none'` だとそれを拒む。
    /// 別のオリジンからの枠を止めるのはこの `frame-ancestors 'self'`（これがあるとブラウザは
    /// `X-Frame-Options` を見ない）。`X-Frame-Options: DENY` は `frame-ancestors` を知らない古いブラウザ向け。
    static let webContentSecurityPolicy =
        "default-src 'self'; script-src 'self'; img-src 'self' blob: data:; "
        + "style-src 'self' 'unsafe-inline' blob:; font-src 'self' blob: data:; media-src 'self' blob:; "
        + "frame-src blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; "
        + "form-action 'none'; frame-ancestors 'self'"

    /// API の説明（Redoc）の道の CSP。Redoc は style 属性と worker を使う。
    static let docsContentSecurityPolicy =
        "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; "
        + "font-src 'self' data:; worker-src 'self' blob:; connect-src 'self'; object-src 'none'; "
        + "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

    static let referrerPolicy = HTTPField.Name("Referrer-Policy")!
    static let frameOptions = HTTPField.Name("X-Frame-Options")!

    /// 共通の 4 つのヘッダと、道に合った CSP を付ける（既にあれば置き換える）。
    /// どちらの CSP にするかは要求の道で決める（応答の中身では決めない）。
    static func apply(to headers: inout HTTPFields, path: String, relaxedPaths: Set<String>) {
        headers[.xContentTypeOptions] = "nosniff"
        headers[referrerPolicy] = "no-referrer"
        headers[frameOptions] = "DENY"
        headers[.crossOriginResourcePolicy] = "same-origin"
        headers[.contentSecurityPolicy] = relaxedPaths.contains(trimmingTrailingSlashes(path))
            ? docsContentSecurityPolicy : webContentSecurityPolicy
    }

    /// 末尾の / を外す（`/docs/` は `/docs` と同じ道に当たるため）。`/` だけはそのまま。
    static func trimmingTrailingSlashes(_ path: String) -> String {
        // UTF-8 の view で数える（`Substring.count` は毎回全体をたどるため、長い道で遅くなる）。
        var trimmed = path.utf8[...]
        while trimmed.count > 1, trimmed.last == UInt8(ascii: "/") { trimmed = trimmed.dropLast() }
        return String(Substring(trimmed))
    }
}

/// 応答に `SecurityHeaders` を付ける中間処理。
///
/// `buildRouter` の最初に登録する（`router.add(middleware:)` は後から登録した道にしか効かない）。
/// 投げられたエラーは `RouterResponder` が鎖の外で応答にするため、ここで応答に変えてからヘッダを付ける。
struct SecurityHeadersMiddleware<Context: RequestContext>: RouterMiddleware {
    let relaxedPaths: Set<String>

    init(relaxedPaths: Set<String>) {
        self.relaxedPaths = relaxedPaths
    }

    func handle(
        _ request: Request, context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        var response: Response
        do {
            response = try await next(request, context)
        } catch let error as any HTTPResponseError {
            response = try error.response(from: request, context: context)
        } catch {
            context.logger.error("Unhandled error: \(String(reflecting: error))")
            response = Response(status: .internalServerError)
        }
        SecurityHeaders.apply(to: &response.headers, path: request.uri.path, relaxedPaths: relaxedPaths)
        return response
    }
}
