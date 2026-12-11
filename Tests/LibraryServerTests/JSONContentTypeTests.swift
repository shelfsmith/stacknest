// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import AppKit
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
import AppCore
@testable import LibraryServer

/// JSON の本文を受ける道は `Content-Type: application/json`（`; charset=…` は可・大文字小文字は問わない）を求め、
/// 違えば 415。確かめは本文を読む前に行う。本文を読まない道・JSON でない本文の道は今までどおり。
@Suite("JSON request bodies require a JSON content type")
struct JSONContentTypeTests {

    // MARK: - 判定の表

    @Test(arguments: ["application/json", "application/json; charset=utf-8", "Application/JSON",
                      "application/json;charset=UTF-8"])
    func acceptedContentTypes(_ value: String) throws {
        var headers = HTTPFields()
        headers[.contentType] = value
        try requireJSONContentType(headers)
    }

    @Test(arguments: [nil, "text/plain", "application/jsonx", "application/x-www-form-urlencoded",
                      "multipart/form-data; boundary=x", ""] as [String?])
    func rejectedContentTypes(_ value: String?) {
        var headers = HTTPFields()
        if let value { headers[.contentType] = value }
        #expect {
            try requireJSONContentType(headers)
        } throws: { error in
            (error as? HTTPError)?.status == .unsupportedMediaType
        }
    }

    // MARK: - 道

    private func admin() -> Grant {
        Grant(id: "adm", label: "admin", token: "ADM", tier: .admin, scope: .all,
              createdAt: Date(timeIntervalSince1970: 0))
    }

    private func grantApp(_ lib: ServedLibrary) -> some ApplicationProtocol {
        let grants = [admin()]
        return LibraryServerCore(config: .init(port: 0, token: "u", editToken: nil, grantsProvider: { grants }),
                                 dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
    }

    @Test func jsonBodyWithTextPlainIs415() async throws {
        let fx = try TestLibraryFixture(name: "CT1", bookCount: 0); defer { fx.cleanup() }
        let body = #"{"label":"x","tier":"read","scope":{"kind":"all"}}"#
        try await grantApp(fx.servedLibrary()).test(.router) { client in
            try await client.execute(uri: "/api/v1/grants", method: .post,
                                     headers: [.authorization: "Bearer ADM", .contentType: "text/plain"],
                                     body: ByteBuffer(string: body)) { r in
                #expect(r.status == .unsupportedMediaType)
            }
            try await client.execute(uri: "/api/v1/grants", method: .post,
                                     headers: [.authorization: "Bearer ADM"],
                                     body: ByteBuffer(string: body)) { r in
                #expect(r.status == .unsupportedMediaType)
            }
        }
    }

    /// 確かめは本文を読む前なので、空の本文でも 400 ではなく 415。
    @Test func emptyBodyWithTextPlainIs415() async throws {
        let fx = try TestLibraryFixture(name: "CT2", bookCount: 0); defer { fx.cleanup() }
        try await grantApp(fx.servedLibrary()).test(.router) { client in
            try await client.execute(uri: "/api/v1/grants", method: .post,
                                     headers: [.authorization: "Bearer ADM", .contentType: "text/plain"]) { r in
                #expect(r.status == .unsupportedMediaType)
            }
        }
    }

    /// 回帰: 本文を読まない POST は Content-Type を見ない。
    @Test func postWithoutDecodingIgnoresContentType() async throws {
        let fx = try TestLibraryFixture(name: "CT3", bookCount: 0); defer { fx.cleanup() }
        try await grantApp(fx.servedLibrary()).test(.router) { client in
            try await client.execute(uri: "/api/v1/session", method: .post,
                                     headers: [.authorization: "Bearer ADM", .contentType: "text/plain"]) { r in
                #expect(r.status == .ok)
            }
        }
    }

    // MARK: - DELETE /lock の任意の本文

    private func lockApp(_ fx: TestLibraryFixture) -> some ApplicationProtocol {
        LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W", adminTier: true),
                          dataSource: StaticLibraryDataSource(libraries: [fx.servedLibrary()])).buildApplication()
    }

    private struct UnlockReply: Decodable { let libraryToken: String }

    private func lockAndUnlock(_ client: some TestClientProtocol, _ uuid: String) async throws -> String {
        let lockBody = try JSONEncoder().encode(LockRequest(password: "secret123"))
        try await client.execute(uri: "/api/v1/libraries/\(uuid)/lock", method: .post,
                                 headers: [.authorization: "Bearer W", .contentType: "application/json"],
                                 body: .init(bytes: Array(lockBody))) { r in
            #expect(r.status == .noContent)
        }
        return try await client.execute(uri: "/api/v1/libraries/\(uuid)/unlock", method: .post,
                                        headers: [.authorization: "Bearer W", .contentType: "application/json"],
                                        body: .init(string: #"{"password":"secret123"}"#)) { r in
            #expect(r.status == .ok)
            return try JSONDecoder().decode(UnlockReply.self, from: Data(buffer: r.body)).libraryToken
        }
    }

    @Test func deleteLockWithTextPlainBodyIs415() async throws {
        let fx = try TestLibraryFixture(name: "CT4", bookCount: 0); defer { fx.cleanup() }
        let uuid = fx.servedLibrary().uuid
        try await lockApp(fx).test(.router) { client in
            let token = try await lockAndUnlock(client, uuid)
            try await client.execute(uri: "/api/v1/libraries/\(uuid)/lock", method: .delete,
                                     headers: [.authorization: "Bearer W", .contentType: "text/plain",
                                               .init("X-Library-Token")!: token],
                                     body: .init(string: #"{"currentPassword":"secret123"}"#)) { r in
                #expect(r.status == .unsupportedMediaType)
            }
        }
        #expect(try fx.db.getLibrarySetting(key: "lock_password_hash") != nil)
    }

    /// 回帰: 空の本文の DELETE /lock は今までどおり（施錠中は現パスワードが無いので 403）。
    @Test func deleteLockWithEmptyTextPlainBodyKeepsCurrentBehavior() async throws {
        let fx = try TestLibraryFixture(name: "CT5", bookCount: 0); defer { fx.cleanup() }
        let uuid = fx.servedLibrary().uuid
        try await lockApp(fx).test(.router) { client in
            let token = try await lockAndUnlock(client, uuid)
            try await client.execute(uri: "/api/v1/libraries/\(uuid)/lock", method: .delete,
                                     headers: [.authorization: "Bearer W", .contentType: "text/plain",
                                               .init("X-Library-Token")!: token]) { r in
                #expect(r.status == .forbidden)
            }
        }
    }

    // MARK: - 回帰: JSON でない本文・部品と同じ形

    /// 回帰: 表紙の差し替え（`image/jpeg`）は JSON の確かめを通らない。
    @Test func coverUploadWithImageJPEGStillWorks() async throws {
        let fx = try TestLibraryFixture(name: "CT6", bookCount: 1); defer { fx.cleanup() }
        let id = 1
        let lib = fx.servedLibrary()
        let app = LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W"),
                                    dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/cover-image", method: .put,
                                     headers: [.authorization: "Bearer W", .contentType: "image/jpeg"],
                                     body: ByteBuffer(bytes: Self.redJPEG())) { r in
                #expect(r.status == .ok)
            }
        }
    }

    private static func redJPEG() -> Data {
        let img = solidColorImage(width: 32, height: 32, red: 255, green: 0, blue: 0)
        let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
        return rep.representation(using: .jpeg, properties: [:])!
    }

    /// 回帰: 部品と同じ形（127.0.0.1 の本の鍵だけの口・本の鍵・名乗り・`Content-Type: application/json`・
    /// Origin なし）の `POST …/progress` が通る。
    @Test func kitShapedProgressPostIsAccepted() async throws {
        let fx = try TestLibraryFixture(name: "CT7", bookCount: 0); defer { fx.cleanup() }
        let (id, _) = try fx.addFolderBook(imageCount: 3)
        let lib = fx.servedLibrary()
        let temp = TemporaryDefaults("json-content-type-kit"); defer { temp.remove() }
        let store = ViewerTokenStore(defaults: temp.defaults)
        let stamp = ViewerTokenRecord.bookStamp(dateAdded: try #require(try lib.db.fetchBook(id: id)).dateAdded)
        let token = store.issue(libraryUUID: lib.uuid, bookID: id, bookStamp: stamp,
                                issuer: .localEndpoint, lockCredential: nil).token
        let app = LibraryServerCore(
            config: .init(host: "127.0.0.1", port: 0, token: "unused-read", editToken: "cli-token",
                          apiOnly: true, adminTier: true,
                          viewerTokens: store, viewerTokenIssuer: .localEndpoint,
                          acceptsPrincipalTokens: false),
            dataSource: StaticLibraryDataSource(libraries: [lib])).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/progress", method: .post,
                                     headers: [.authorization: "Bearer \(token)",
                                               HTTPField.Name("X-StackNest-Viewer")!: "com.example.viewer/1.0; format=1",
                                               .contentType: "application/json"],
                                     body: .init(string: #"{"page":2}"#)) { r in
                #expect(r.status == .ok)
            }
        }
        #expect(try fx.db.loadViewerState(bookID: id).lastPage == 2)
    }
}
