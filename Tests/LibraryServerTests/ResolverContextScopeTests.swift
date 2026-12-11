// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import NIOEmbedded
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// コンテキストの scope の既定は空（認証が刻まない限りどの書庫も読めない）。
/// 本の鍵の主体は、記録した本の道でだけ resolver を通る（ほかの本の道は 403）。
@Suite("Request context scope defaults and book-token resolution")
struct ResolverContextScopeTests {

    /// 本の鍵の認証と同じ形に、本と scope だけを刻む中間処理。
    struct StampBookAccess: RouterMiddleware {
        typealias Context = LibraryRequestContext
        let libraryUUID: String
        let bookID: Int
        let bookStamp: String?
        func handle(_ request: Request, context: Context,
                    next: (Request, Context) async throws -> Response) async throws -> Response {
            var ctx = context
            ctx.scope = .libraries([libraryUUID])
            ctx.viewerBook = ViewerBookAccess(libraryUUID: libraryUUID, bookID: bookID, lockFingerprint: nil,
                                              bookStamp: bookStamp)
            return try await next(request, ctx)
        }
    }

    private func makeApp(_ f: TestLibraryFixture, recordedBook: Int) throws -> some ApplicationProtocol {
        let lib = f.servedLibrary()
        let row = try #require(try f.db.fetchBook(id: recordedBook))
        let stamp = ViewerTokenRecord.bookStamp(dateAdded: row.dateAdded)
        let resolver = LibraryResolver(dataSource: StaticLibraryDataSource(libraries: [lib]),
                                       tokenStore: LibraryTokenStore())
        let router = Router(context: LibraryRequestContext.self)
        router.group("stamped")
            .add(middleware: StampBookAccess(libraryUUID: lib.uuid, bookID: recordedBook, bookStamp: stamp))
            .get("libraries/:lib/books/:id") { request, context in
                _ = try await resolver.resolveBook(request, context)
                return "ok"
            }
        router.get("plain/libraries/:lib/books/:id") { request, context in
            _ = try await resolver.resolveBook(request, context)
            return "ok"
        }
        return Application(router: router)
    }

    @Test func defaultScopeIsEmpty() {
        let context = LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(),
                                                          logger: Logger(label: "scope-default-test")))
        #expect(context.scope == .libraries([]))
    }

    @Test func routeWithoutStampedScopeDoesNotResolve() async throws {
        let f = try TestLibraryFixture(name: "RS1", bookCount: 2); defer { f.cleanup() }
        let lib = f.servedLibrary()
        try await makeApp(f, recordedBook: 1).test(.router) { client in
            try await client.execute(uri: "/plain/libraries/\(lib.uuid)/books/1", method: .get) { r in
                #expect(r.status == .notFound)
            }
        }
    }

    @Test func bookTokenOnAnotherBookIsForbidden() async throws {
        let f = try TestLibraryFixture(name: "RS2", bookCount: 2); defer { f.cleanup() }
        let lib = f.servedLibrary()
        try await makeApp(f, recordedBook: 1).test(.router) { client in
            try await client.execute(uri: "/stamped/libraries/\(lib.uuid)/books/2", method: .get) { r in
                #expect(r.status == .forbidden)
            }
        }
    }

    // 回帰: 記録した本の道は通る。
    @Test func bookTokenOnRecordedBookResolves() async throws {
        let f = try TestLibraryFixture(name: "RS3", bookCount: 2); defer { f.cleanup() }
        let lib = f.servedLibrary()
        try await makeApp(f, recordedBook: 1).test(.router) { client in
            try await client.execute(uri: "/stamped/libraries/\(lib.uuid)/books/1", method: .get) { r in
                #expect(r.status == .ok)
            }
        }
    }
}
