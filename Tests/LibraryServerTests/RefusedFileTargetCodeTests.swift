// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
import AppCore
import StackroomFormat
@testable import LibraryServer

/// 受け入れられない差し替え先・ゴミ箱へ送れない対象の 403 は、本文に code を持つ。
/// ほかの 403（錠のパスワード違い・グラントの権限の超過）は今までどおり code を持たない。
@Suite("Coded 403 for refused file targets")
struct RefusedFileTargetCodeTests {
    private struct Reply { let status: HTTPResponse.Status; let code: String? }

    private func app(_ libraries: [ServedLibrary], local: Bool = false,
                     trashFile: (@Sendable (URL) throws -> URL?)? = nil) -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", trashFile: trashFile, adminTier: true,
                          enableLocalLibraryControl: local, allowsPathOperations: { true }),
            dataSource: StaticLibraryDataSource(libraries: libraries)
        ).buildApplication()
    }

    private func send(_ app: some ApplicationProtocol, _ method: HTTPRequest.Method, _ uri: String,
                      body: String? = nil, token: String = "W") async throws -> Reply {
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1\(uri)", method: method,
                headers: [.authorization: "Bearer \(token)", .contentType: "application/json"],
                body: body.map { ByteBuffer(string: $0) }
            ) { r in
                let obj = try? JSONSerialization.jsonObject(with: Data(buffer: r.body)) as? [String: Any]
                let code = (obj?["error"] as? [String: Any])?["code"] as? String
                return Reply(status: r.status, code: code)
            }
        }
    }

    private func insertRow(_ fixture: TestLibraryFixture, path: String) throws -> Int {
        try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "row", path: path, dateAdded: Date()))
    }

    private final class TrashRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var moved: [String] = []
        var paths: [String] { lock.withLock { moved } }
        func trash(_ url: URL) throws -> URL? {
            lock.withLock { moved.append(url.path) }
            return nil
        }
    }

    // MARK: - relink

    @Test(arguments: [false, true])
    func refusedRelinkTargetHasCode(local: Bool) async throws {
        let fixture = try TestLibraryFixture(name: "RFTRelink", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try insertRow(fixture, path: fixture.outsideDirectory.appendingPathComponent("a.zip").path)
        let missing = fixture.outsideDirectory.appendingPathComponent("missing.zip").path
        let body = String(decoding: try JSONEncoder().encode(RelinkRequest(newPath: missing)), as: UTF8.self)
        let lib = fixture.servedLibrary()
        let reply = try await send(app([lib], local: local), .post,
                                   "/libraries/\(lib.uuid)/books/\(bookID)/relink", body: body)
        #expect(reply.status == .forbidden)
        #expect(reply.code == "path_not_acceptable")
    }

    // MARK: - trash

    /// 保存されたパスから動かす対象を決められない行。
    @Test func trashWithUnresolvableTargetHasCode() async throws {
        let fixture = try TestLibraryFixture(name: "RFTTrash1", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try insertRow(fixture, path: "relative/a.zip")
        let recorder = TrashRecorder()
        let lib = fixture.servedLibrary()
        let reply = try await send(app([lib], trashFile: recorder.trash), .delete,
                                   "/libraries/\(lib.uuid)/books/\(bookID)?trash=true")
        #expect(reply.status == .forbidden)
        #expect(reply.code == "trash_not_acceptable")
        #expect(recorder.paths.isEmpty)
        #expect(try fixture.db.fetchBook(id: bookID) != nil)
    }

    /// ほかの本を含むディレクトリを指す行。
    @Test func trashOfDirectoryHoldingOtherBooksHasCode() async throws {
        let fixture = try TestLibraryFixture(name: "RFTTrash2", bookCount: 0)
        defer { fixture.cleanup() }
        let dir = fixture.outsideDirectory.appendingPathComponent("D")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("p".utf8).write(to: dir.appendingPathComponent("p0.jpg"))
        let inner = dir.appendingPathComponent("b.zip")
        try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: inner)
        _ = try insertRow(fixture, path: inner.path)
        let bookID = try insertRow(fixture, path: dir.path)
        let recorder = TrashRecorder()
        let lib = fixture.servedLibrary()
        let reply = try await send(app([lib], trashFile: recorder.trash), .delete,
                                   "/libraries/\(lib.uuid)/books/\(bookID)?trash=true")
        #expect(reply.status == .forbidden)
        #expect(reply.code == "trash_not_acceptable")
        #expect(recorder.paths.isEmpty)
    }

    /// 文は要求の言語で出る。
    @Test(arguments: [
        ("en", "path_not_acceptable", "A book can't be relinked to this location."),
        ("ja", "path_not_acceptable", "この場所のファイルには再リンクできません"),
        ("en", "trash_not_acceptable", "This book's file can't be moved to the Trash."),
        ("ja", "trash_not_acceptable", "この本のファイルはゴミ箱へ送れません"),
    ])
    func codedBodyUsesRequestLanguage(language: String, code: String, message: String) async throws {
        let router = Router()
        router.add(middleware: LanguageMiddleware())
        router.get("gate") { _, _ -> String in
            throw code == "path_not_acceptable"
                ? LibraryServerCore.pathNotAcceptable() : LibraryServerCore.trashNotAcceptable()
        }
        try await Application(router: router).test(.router) { client in
            try await client.execute(uri: "/gate", method: .get, headers: [.acceptLanguage: language]) { response in
                #expect(response.status == .forbidden)
                let body = try JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
                #expect(body.error.code == code)
                #expect(body.error.message == message)
            }
        }
    }

    // MARK: - other 403s stay without a code

    @Test func wrongCurrentLockPasswordStaysUncoded() async throws {
        let fixture = try TestLibraryFixture(name: "RFTLock", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        try await app([lib]).test(.router) { client in
            func call(_ method: HTTPRequest.Method, _ body: String, libraryToken: String? = nil) async throws -> Reply {
                var headers: HTTPFields = [.authorization: "Bearer W", .contentType: "application/json"]
                if let libraryToken { headers[.init("X-Library-Token")!] = libraryToken }
                return try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/lock", method: method,
                                                headers: headers, body: ByteBuffer(string: body)) { r in
                    let obj = try? JSONSerialization.jsonObject(with: Data(buffer: r.body)) as? [String: Any]
                    return Reply(status: r.status, code: (obj?["error"] as? [String: Any])?["code"] as? String)
                }
            }
            #expect(try await call(.post, #"{"password":"pw1"}"#).status == .noContent)
            let libraryToken = try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: ByteBuffer(string: #"{"password":"pw1"}"#)
            ) { r in
                (try? JSONDecoder().decode(UnlockReply.self, from: Data(buffer: r.body)))?.libraryToken ?? ""
            }
            let change = try await call(.post, #"{"password":"pw2","currentPassword":"x"}"#, libraryToken: libraryToken)
            #expect(change.status == .forbidden)
            #expect(change.code == nil)
            let remove = try await call(.delete, #"{"currentPassword":"x"}"#, libraryToken: libraryToken)
            #expect(remove.status == .forbidden)
            #expect(remove.code == nil)
        }
    }

    @Test func grantBeyondCallerStaysUncoded() async throws {
        let fixture = try TestLibraryFixture(name: "RFTGrant", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let repo = InMemoryGrantRepository(initial: [
            Grant(id: "sa", label: "a", token: "SA", tier: .admin, scope: .libraries([lib.uuid]),
                  createdAt: Date(timeIntervalSince1970: 0)),
            Grant(id: "se", label: "e", token: "SE", tier: .edit, scope: .libraries([lib.uuid]),
                  createdAt: Date(timeIntervalSince1970: 0)),
        ])
        let app = LibraryServerCore(
            config: .init(port: 0, token: "u", editToken: nil, grantRepository: repo),
            dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
        let cases: [(HTTPRequest.Method, String, String)] = [
            (.post, "/grants", #"{"label":"x","tier":"read","scope":{"all":{}}}"#),
            (.patch, "/grants/se", #"{"scope":{"all":{}}}"#),
        ]
        for (method, uri, body) in cases {
            let reply = try await send(app, method, uri, body: body, token: "SA")
            #expect(reply.status == .forbidden, "\(method) \(uri)")
            #expect(reply.code == nil, "\(method) \(uri)")
        }
    }
}
