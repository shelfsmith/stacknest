// SPDX-License-Identifier: MIT
import Testing
import Foundation
import HTTPTypes
import Hummingbird
import Logging
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// admin の口（グラントの無い固定の鍵の口・127.0.0.1 の口）では、編集用の鍵だけが admin になる。
/// 読み取り用の鍵は照らさず、編集用の鍵の無い口には主体が無い。
@Suite("The admin endpoint accepts only the edit key")
struct AdminTierCredentialTests {

    /// 中間処理を直接呼ぶための最小のコンテキスト（ロガーだけを持つ）。
    struct ProbeContext: RequestContext, RoleHoldingContext {
        struct Source: RequestContextSource { let logger: Logger }
        var coreContext: CoreRequestContextStorage
        var role: TokenRole = .read
        var tier: AccessTier = .read
        var scope: GrantScope = .all
        var grantID: String = "legacy"
        var fixedCredentialPrincipal: String? = nil
        var viewerBook: ViewerBookAccess? = nil
        init(source: Source) { coreContext = .init(source: source) }
    }

    private final class SeenContext: @unchecked Sendable { var value: ProbeContext? }

    private func middleware(editToken: String?) -> BearerAuthMiddleware<ProbeContext> {
        BearerAuthMiddleware<ProbeContext>(
            token: "READ-KEY", editToken: editToken, adminTier: true,
            grantsProvider: nil, sessionTokenStore: SessionTokenStore(ttl: .seconds(60)))
    }

    private func pass(_ mw: BearerAuthMiddleware<ProbeContext>, bearer: String) async throws -> ProbeContext {
        var headers = HTTPFields()
        headers[.authorization] = "Bearer \(bearer)"
        let request = Request(
            head: HTTPRequest(method: .get, scheme: "http", authority: "127.0.0.1", path: "/api/v1/libraries",
                              headerFields: headers),
            body: RequestBody(buffer: ByteBuffer()))
        let context = ProbeContext(source: .init(logger: Logger(label: "admin-tier-credential-test")))
        let seen = SeenContext()
        _ = try await mw.handle(request, context: context) { _, ctx in
            seen.value = ctx
            return Response(status: .ok)
        }
        return try #require(seen.value)
    }

    private func expectUnauthorized(_ mw: BearerAuthMiddleware<ProbeContext>, bearer: String,
                                    sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            _ = try await pass(mw, bearer: bearer)
            Issue.record("Bearer \(bearer) should be 401", sourceLocation: sourceLocation)
        } catch let error as HTTPError {
            #expect(error.status == .unauthorized, sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected \(error)", sourceLocation: sourceLocation)
        }
    }

    @Test func editKeyIsAdmin() async throws {
        let ctx = try await pass(middleware(editToken: "EDIT-KEY"), bearer: "EDIT-KEY")
        #expect(ctx.tier == .admin)
        #expect(ctx.role == .write)
        #expect(ctx.scope == .all)
    }

    @Test func readKeyIsRejected() async {
        await expectUnauthorized(middleware(editToken: "EDIT-KEY"), bearer: "READ-KEY")
    }

    @Test func withoutEditKeyNoKeyIsAccepted() async {
        let mw = middleware(editToken: nil)
        await expectUnauthorized(mw, bearer: "READ-KEY")
        await expectUnauthorized(mw, bearer: "EDIT-KEY")
    }
}
