// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import HTTPTypes
import LibraryStore
import StackroomFormat
@testable import LibraryServer

@Suite("File endpoint")
struct FileEndpointTests {
    @Test func fileReturnsOriginalBytes() async throws {
        let fixture = try TestLibraryFixture(name: "F", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/file", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                // zip マジック PK\x03\x04
                #expect(Data(buffer: response.body).prefix(2) == Data([0x50, 0x4B]))
                #expect(response.headers[.eTag] != nil)
                #expect(response.headers[.contentType] == "application/octet-stream")
            }
        }
    }

    /// path がディスク上に存在しない本 → 404（ダミー path の本）。
    @Test func missingFileIs404() async throws {
        let fixture = try TestLibraryFixture(name: "F2", bookCount: 1)   // path nil/不在の本
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/file", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    // MARK: - 施錠した書庫の Cache-Control

    /// 書庫の鍵で `/file` を取り、応答の Cache-Control を返す。
    private func fileCacheControl(locked: Bool) async throws -> String? {
        let fixture = try TestLibraryFixture(name: locked ? "FLocked" : "FOpen", bookCount: 0,
                                             locked: locked, password: "pw-file")
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        return try await app.test(.router) { client in
            var headers: HTTPFields = [.authorization: "Bearer tk"]
            if locked {
                try await client.execute(
                    uri: "/api/v1/libraries/\(lib.uuid)/unlock", method: .post,
                    headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                    body: ByteBuffer(string: #"{"password":"pw-file"}"#)
                ) { resp in
                    #expect(resp.status == .ok)
                    struct R: Decodable { let libraryToken: String }
                    headers[HTTPField.Name("X-Library-Token")!] =
                        try JSONDecoder().decode(R.self, from: Data(buffer: resp.body)).libraryToken
                }
            }
            return try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/file", method: .get,
                headers: headers
            ) { response in
                #expect(response.status == .ok)
                return response.headers[.cacheControl]
            }
        }
    }

    /// 施錠した書庫の本体は、鍵で取れても保存させない（no-store）。
    @Test func lockedLibraryFileIsNoStore() async throws {
        #expect(try await fileCacheControl(locked: true) == "no-store")
    }

    /// 施錠していない書庫は今のまま（Cache-Control を付けない）。回帰。
    @Test func unlockedLibraryFileHasNoCacheControl() async throws {
        #expect(try await fileCacheControl(locked: false) == nil)
    }

    // MARK: - Stored path checks

    private func fileStatus(_ fixture: TestLibraryFixture, path: String) async throws -> HTTPResponse.Status {
        let bookID = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "row", path: path, dateAdded: Date()))
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        return try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/file", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                response.status
            }
        }
    }

    /// 行がライブラリのパッケージの中を指していれば 404。
    @Test func fileRefusesRowInsidePackage() async throws {
        let fixture = try TestLibraryFixture(name: "FPkg", bookCount: 0)
        defer { fixture.cleanup() }
        let path = fixture.bundleURL.appendingPathComponent("library.sqlite").path
        #expect(try await fileStatus(fixture, path: path) == .notFound)
    }

    /// 行がディレクトリ（フォルダ本）を指していれば 404（ファイルだけを返す）。
    @Test func fileRefusesDirectoryRow() async throws {
        let fixture = try TestLibraryFixture(name: "FDir", bookCount: 0)
        defer { fixture.cleanup() }
        let (_, dir) = try fixture.addFolderBook(imageCount: 2)
        #expect(try await fileStatus(fixture, path: dir.path) == .notFound)
    }

    /// 拡張子が無く、本として開けないファイルは 404。
    @Test func fileRefusesUnreadableRow() async throws {
        let fixture = try TestLibraryFixture(name: "FText", bookCount: 0)
        defer { fixture.cleanup() }
        let url = fixture.outsideDirectory.appendingPathComponent("notes")
        try Data("plain text, not a book".utf8).write(to: url)
        #expect(try await fileStatus(fixture, path: url.path) == .notFound)
    }

    /// 拡張子が無くても、中身が書庫として開ければ 200。
    @Test func fileServesArchiveWithoutExtension() async throws {
        let fixture = try TestLibraryFixture(name: "FNoExt", bookCount: 0)
        defer { fixture.cleanup() }
        let url = try fixture.copyFixtureZipOutside(named: "three_pages", as: "archive")
        #expect(try await fileStatus(fixture, path: url.path) == .ok)
    }

    /// 動画とテキストは登録できる拡張子なので 200。
    @Test func fileServesVideoAndText() async throws {
        let fixture = try TestLibraryFixture(name: "FMedia", bookCount: 0)
        defer { fixture.cleanup() }
        for name in ["a.mp4", "a.txt"] {
            let url = fixture.outsideDirectory.appendingPathComponent(name)
            try Data("content".utf8).write(to: url)
            #expect(try await fileStatus(fixture, path: url.path) == .ok, "\(name)")
        }
    }

    // MARK: - Bytes and headers by size

    /// どの大きさでも、本文は原本と同じバイト、見出しは大きさ・ETag・種類・施錠時の no-store がそろう。
    @Test func sameBytesAndHeaders() async throws {
        let chunk = RequestLimits().fileChunkBytes
        let sizes = [0, 1, chunk - 1, chunk, chunk + 1, 3 * 1_024 * 1_024]
        for locked in [false, true] {
            let fixture = try TestLibraryFixture(name: locked ? "FSizesLocked" : "FSizes", bookCount: 0,
                                                 locked: locked, password: "pw-file")
            defer { fixture.cleanup() }
            var books: [(id: Int, data: Data, type: String)] = []
            for (index, size) in sizes.enumerated() {
                let isEPUB = index % 2 == 1
                let url = fixture.outsideDirectory.appendingPathComponent("s\(index).\(isEPUB ? "epub" : "mp4")")
                let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
                try data.write(to: url)
                let id = try fixture.db.insertBookReturningID(
                    BookRecord(id: 0, title: "s\(index)", path: url.path, dateAdded: Date()))
                books.append((id, data, isEPUB ? "application/epub+zip" : "application/octet-stream"))
            }
            let served = books
            let lib = fixture.servedLibrary()
            let app = LibraryServerCore(
                config: .init(port: 0, token: "tk"),
                dataSource: StaticLibraryDataSource(libraries: [lib])
            ).buildApplication()
            try await app.test(.router) { client in
                var headers: HTTPFields = [.authorization: "Bearer tk"]
                if locked {
                    headers[HTTPField.Name("X-Library-Token")!] = try await client.execute(
                        uri: "/api/v1/libraries/\(lib.uuid)/unlock", method: .post,
                        headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                        body: ByteBuffer(string: #"{"password":"pw-file"}"#)
                    ) { resp in
                        struct R: Decodable { let libraryToken: String }
                        return try JSONDecoder().decode(R.self, from: Data(buffer: resp.body)).libraryToken
                    }
                }
                for book in served {
                    let row = try #require(try lib.db.fetchBook(id: book.id))
                    try await client.execute(
                        uri: "/api/v1/libraries/\(lib.uuid)/books/\(book.id)/file", method: .get, headers: headers
                    ) { response in
                        #expect(response.status == .ok)
                        #expect(Data(buffer: response.body) == book.data, "size \(book.data.count)")
                        #expect(response.headers[.contentLength] == String(book.data.count))
                        #expect(response.headers[.eTag] == bookETag(for: row))
                        #expect(response.headers[.contentType] == book.type)
                        #expect(response.headers[.cacheControl] == (locked ? "no-store" : nil))
                    }
                }
            }
        }
    }
}
