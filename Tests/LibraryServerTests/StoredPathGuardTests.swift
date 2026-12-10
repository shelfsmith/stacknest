// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryStore
import AppCore
import StackroomFormat
import LibraryServerAPI
@testable import LibraryServer

/// 保存された本のパスを開く・動かす前の確かめ（読み出しの道・ゴミ箱・重複スキャン）。
@Suite("Stored book path checks")
struct StoredPathGuardTests {
    // MARK: - helpers

    private func app(_ libraries: [ServedLibrary], trashFile: (@Sendable (URL) throws -> URL?)? = nil)
        -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", trashFile: trashFile, adminTier: true,
                          allowsPathOperations: { true }),
            dataSource: StaticLibraryDataSource(libraries: libraries)
        ).buildApplication()
    }

    private func insertRow(_ fixture: TestLibraryFixture, path: String) throws -> Int {
        try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "row", path: path, dateAdded: Date()))
    }

    private func setWatchedFolders(_ fixture: TestLibraryFixture, _ paths: [URL]) throws {
        let folders = paths.enumerated().map { WatchedFolder(id: "w\($0.offset)", path: $0.element.path, enabled: true) }
        let data = try JSONEncoder().encode(folders)
        try fixture.db.setLibrarySetting(key: "watched_folders", value: String(decoding: data, as: UTF8.self))
    }

    private func status(_ app: some ApplicationProtocol, _ uri: String,
                        method: HTTPRequest.Method = .get) async throws -> HTTPResponse.Status {
        try await app.test(.router) { client in
            try await client.execute(uri: uri, method: method, headers: [.authorization: "Bearer W"]) { response in
                response.status
            }
        }
    }

    private func coverCandidates(_ app: some ApplicationProtocol, _ base: String) async throws -> [String] {
        try await app.test(.router) { client in
            try await client.execute(uri: base + "/cover-candidates", method: .get,
                                     headers: [.authorization: "Bearer W"]) { response in
                #expect(response.status == .ok, "\(base)")
                return (try? JSONDecoder().decode(CoverCandidatesDTO.self, from: Data(buffer: response.body)))?.entries ?? []
            }
        }
    }

    /// 直下に画像を置いたディレクトリを作る。
    private func makeImageFolder(_ url: URL, count: Int = 2) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for i in 0..<count {
            try Data("page\(i)".utf8).write(to: url.appendingPathComponent("p\(i).jpg"))
        }
    }

    /// 移す代わりに、渡された URL を記録して、置き場のディレクトリへ動かす trash の関数。
    private final class TrashRecorder: @unchecked Sendable {
        let bin: URL
        private let lock = NSLock()
        private var moved: [String] = []
        init(bin: URL) throws {
            self.bin = bin
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        }
        var paths: [String] { lock.withLock { moved } }
        func trash(_ url: URL) throws -> URL? {
            let dst = bin.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: dst)
            lock.withLock { moved.append(url.path) }
            return dst
        }
    }

    // MARK: - reading routes

    /// 行が配信中の別の書庫の中の画像を指していると、ページ・manifest・entry-image・cover-candidates が 404。
    @Test func pagesRefuseRowInsidePackage() async throws {
        let a = try TestLibraryFixture(name: "PkgA", bookCount: 0)
        let b = try TestLibraryFixture(name: "PkgB", bookCount: 1)
        defer { a.cleanup(); b.cleanup() }
        try b.addLargeCover(bookID: 1)
        let image = b.bundleURL.appendingPathComponent("Thumbnails/1/thumbnail.jpg")
        let bookID = try insertRow(a, path: image.path)
        let libA = a.servedLibrary()
        let app = app([libA, b.servedLibrary()])
        let base = "/api/v1/libraries/\(libA.uuid)/books/\(bookID)"
        for suffix in ["/pages/0", "/manifest", "/entry-image?name=thumbnail.jpg", "/cover-candidates"] {
            #expect(try await status(app, base + suffix) == .notFound, "\(suffix)")
        }
    }

    /// 行が配信中の別の書庫の中の画像を指していると、表紙の作り直しと表紙の指定は 404 で、何も書かない。
    @Test func coverRoutesRefuseRowInsidePackage() async throws {
        let a = try TestLibraryFixture(name: "CoverPkgA", bookCount: 0)
        let b = try TestLibraryFixture(name: "CoverPkgB", bookCount: 1)
        defer { a.cleanup(); b.cleanup() }
        try b.addLargeCover(bookID: 1)
        let image = b.bundleURL.appendingPathComponent("Thumbnails/1/thumbnail.jpg")
        let bookID = try insertRow(a, path: image.path)
        let libA = a.servedLibrary()
        let app = app([libA, b.servedLibrary()])
        let base = "/api/v1/libraries/\(libA.uuid)/books/\(bookID)"
        #expect(try await status(app, base + "/cover/regenerate", method: .post) == .notFound)
        let body = ByteBuffer(bytes: try JSONEncoder().encode(
            CoverUpdateRequest(coverImageName: "thumbnail.jpg", setCoverImageName: true)))
        let putStatus = try await app.test(.router) { client in
            try await client.execute(uri: base + "/cover", method: .put,
                                     headers: [.authorization: "Bearer W", .contentType: "application/json"],
                                     body: body) { response in response.status }
        }
        #expect(putStatus == .notFound)
        #expect(try a.db.fetchBook(id: bookID)?.coverImageName == nil)
        let thumb = a.bundleURL.appendingPathComponent("Thumbnails/\(bookID)/thumbnail.jpg")
        #expect(!FileManager.default.fileExists(atPath: thumb.path))
    }

    /// 監視フォルダの中のふつうの本（cbz・EPUB・PDF・フォルダ本）は、どの読み出しの道でも今どおり読める。
    /// 置き場は `/tmp`（リンクを通る綴り）の下で、さらにリンクしたディレクトリを通る綴りの行も読める。
    @Test func ordinaryBooksStillServeOnAllRoutes() async throws {
        let fixture = try TestLibraryFixture(name: "Ordinary", bookCount: 0)
        let root = URL(fileURLWithPath: "/tmp/sn-ordinary-\(UUID().uuidString)")
        defer {
            fixture.cleanup()
            try? FileManager.default.removeItem(at: root)
        }
        let watched = root.appendingPathComponent("W")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        let linked = root.appendingPathComponent("L")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: watched)
        try setWatchedFolders(fixture, [watched])

        let zip = try fixture.copyFixtureZipOutside(named: "three_pages")
        try FileManager.default.copyItem(at: zip, to: watched.appendingPathComponent("a.cbz"))
        let pdf = try #require(Bundle.module.url(forResource: "1page", withExtension: "pdf", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: pdf, to: watched.appendingPathComponent("c.pdf"))
        try Data("not a real book".utf8).write(to: watched.appendingPathComponent("b.epub"))
        try makeImageFolder(watched.appendingPathComponent("F"))

        struct Case { let path: String; let pages: Bool; let file: Bool }
        let cases = [
            Case(path: watched.appendingPathComponent("a.cbz").path, pages: true, file: true),
            Case(path: linked.appendingPathComponent("a.cbz").path, pages: true, file: true),
            Case(path: watched.appendingPathComponent("c.pdf").path, pages: true, file: true),
            Case(path: watched.appendingPathComponent("b.epub").path, pages: false, file: true),
            Case(path: watched.appendingPathComponent("F").path, pages: true, file: false),
            Case(path: linked.appendingPathComponent("F").path, pages: true, file: false),
        ]
        let lib = fixture.servedLibrary()
        let app = app([lib])
        for c in cases {
            let bookID = try insertRow(fixture, path: c.path)
            let base = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)"
            #expect(try await status(app, base + "/manifest") == .ok, "manifest \(c.path)")
            if c.pages {
                #expect(try await status(app, base + "/pages/0") == .ok, "pages \(c.path)")
                let names = try await coverCandidates(app, base)
                #expect(!names.isEmpty, "candidates \(c.path)")
                if let first = names.first,
                   let encoded = first.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                    #expect(try await status(app, base + "/entry-image?name=\(encoded)") == .ok, "entry-image \(c.path)")
                }
            }
            if c.file {
                #expect(try await status(app, base + "/file") == .ok, "file \(c.path)")
            }
        }
    }

    /// 原本が無い（確かめでは断らない）行は、manifest とページが今どおり 500（断った行の 404 と区別する）。
    @Test func missingFileKeepsServerErrorOnManifestAndPages() async throws {
        let fixture = try TestLibraryFixture(name: "MissingFile", bookCount: 0)
        defer { fixture.cleanup() }
        let gone = fixture.outsideDirectory.appendingPathComponent("gone.zip")
        let bookID = try insertRow(fixture, path: gone.path)
        let lib = fixture.servedLibrary()
        let app = app([lib])
        let base = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)"
        for suffix in ["/manifest", "/pages/0"] {
            #expect(try await status(app, base + suffix) == .internalServerError, "\(suffix)")
        }
    }

    /// 形式は、リンクの先の実体のファイル名で決まる: 拡張子の無いファイルを指す `x.pdf` のリンクは `/file` で返さない。
    @Test func fileUsesExtensionOfLinkedFile() async throws {
        let fixture = try TestLibraryFixture(name: "LinkedExt", bookCount: 0)
        defer { fixture.cleanup() }
        let pdf = try #require(Bundle.module.url(forResource: "1page", withExtension: "pdf", subdirectory: "Fixtures"))
        let target = fixture.outsideDirectory.appendingPathComponent("blob")
        try FileManager.default.copyItem(at: pdf, to: target)
        let link = fixture.outsideDirectory.appendingPathComponent("x.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let bookID = try insertRow(fixture, path: link.path)
        let lib = fixture.servedLibrary()
        let app = app([lib])
        #expect(try await status(app, "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/file") == .notFound)
    }

    /// 表紙の画像が無い行の表紙は、If-None-Match の値によらず 404。
    @Test func coverWithoutThumbnailIsNotFound() async throws {
        let fixture = try TestLibraryFixture(name: "CoverNoThumb", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try insertRow(fixture, path: fixture.bundleURL.appendingPathComponent("library.sqlite").path)
        let row = try #require(try fixture.db.fetchBook(id: bookID))
        let lib = fixture.servedLibrary()
        let app = app([lib])
        let base = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover"
        for (uri, tag) in [(base, bookETag(for: row)), (base + "?maxw=64", maxwETag(bookETag(for: row), maxw: 64))] {
            let status = try await app.test(.router) { client in
                try await client.execute(uri: uri, method: .get,
                                         headers: [.authorization: "Bearer W", .ifNoneMatch: tag]) { $0.status }
            }
            #expect(status == .notFound, "\(uri)")
        }
    }

    /// `/file` の content-type と manifest の `format` は、行の先の実体のファイル名で決まる。
    @Test func formatFollowsLinkedFileName() async throws {
        let fixture = try TestLibraryFixture(name: "LinkedFormat", bookCount: 0)
        defer { fixture.cleanup() }
        let dir = fixture.outsideDirectory
        let realEPUB = dir.appendingPathComponent("novel-real.epub")
        try Data("not a real book".utf8).write(to: realEPUB)
        let zip = try fixture.copyFixtureZipOutside(named: "three_pages", as: "pages.zip")
        func link(_ name: String, to target: URL) throws -> String {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            return url.path
        }
        let epubAsEPUB = try insertRow(fixture, path: try link("x.epub", to: realEPUB))
        let epubAsZip = try insertRow(fixture, path: try link("z.zip", to: realEPUB))
        let zipAsEPUB = try insertRow(fixture, path: try link("y.epub", to: zip))
        let lib = fixture.servedLibrary()
        let app = app([lib])
        let base = "/api/v1/libraries/\(lib.uuid)/books/"

        func file(_ id: Int) async throws -> (HTTPResponse.Status, String?) {
            try await app.test(.router) { client in
                try await client.execute(uri: base + "\(id)/file", method: .get,
                                         headers: [.authorization: "Bearer W"]) { ($0.status, $0.headers[.contentType]) }
            }
        }
        func manifest(_ id: Int) async throws -> (HTTPResponse.Status, String?) {
            try await app.test(.router) { client in
                try await client.execute(uri: base + "\(id)/manifest", method: .get,
                                         headers: [.authorization: "Bearer W"]) { response in
                    (response.status, (try? JSONDecoder().decode(ManifestDTO.self, from: Data(buffer: response.body)))?.format)
                }
            }
        }

        for id in [epubAsEPUB, epubAsZip] {
            let (status, type) = try await file(id)
            #expect(status == .ok, "file \(id)")
            #expect(type == "application/epub+zip", "file \(id)")
            #expect(try await manifest(id).0 == .ok, "manifest \(id)")
        }
        let (zipStatus, zipType) = try await file(zipAsEPUB)
        #expect(zipStatus == .ok)
        #expect(zipType == "application/octet-stream")
        let (manifestStatus, format) = try await manifest(zipAsEPUB)
        #expect(manifestStatus == .ok)
        #expect(format == "archive")
    }

    // MARK: - trash

    /// 行のパスの最後がリンクなら、ゴミ箱へ移すのはリンクで、リンクの先のファイルは残る。
    /// 取り消すと、リンクが元の場所に戻る（絶対パスのリンクも、相対パスのリンクも）。
    @Test(arguments: [false, true])
    func trashMovesLinkAndRestorePutsItBack(relative: Bool) async throws {
        let fixture = try TestLibraryFixture(name: "TrashLink", bookCount: 0)
        defer { fixture.cleanup() }
        let watched = fixture.outsideDirectory.appendingPathComponent("W")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try setWatchedFolders(fixture, [watched])
        let target = fixture.outsideDirectory.appendingPathComponent("elsewhere/real.zip")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: target)
        let link = watched.appendingPathComponent("link.zip")
        let destination = relative ? "../elsewhere/real.zip" : target.path
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
        let bookID = try insertRow(fixture, path: link.path)
        // The bin sits at a different depth, so a relative link does not resolve once it is there.
        let recorder = try TrashRecorder(bin: fixture.outsideDirectory.appendingPathComponent("bin/a/b"))
        let lib = fixture.servedLibrary()
        let app = app([lib], trashFile: recorder.trash)
        let isLink: @Sendable (URL) -> Bool = { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
        }
        try await app.test(.router) { client in
            let dto = try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)?trash=true", method: .delete,
                headers: [.authorization: "Bearer W"]
            ) { response in
                #expect(response.status == .ok)
                return try JSONDecoder().decode(BookRestoreDTO.self, from: Data(buffer: response.body))
            }
            #expect(!isLink(link))
            #expect(FileManager.default.fileExists(atPath: target.path))
            let expected = try #require(BookFileGuard.existingResolvedEntry(watched.path)).appendingPathComponent("link.zip").path
            #expect(recorder.paths == [expected])

            let body = try JSONEncoder().encode([dto])
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/restore", method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { response in
                #expect(response.status == .ok)
            }
        }
        #expect(isLink(link))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == destination)
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(try fixture.db.fetchBook(id: bookID)?.path == link.path)
    }

    /// 監視フォルダの祖先のディレクトリを指す行はゴミ箱に移さない（403・動かない）。
    @Test func trashRefusesAncestorOfWatchFolder() async throws {
        let fixture = try TestLibraryFixture(name: "TrashWatch", bookCount: 0)
        defer { fixture.cleanup() }
        let parent = fixture.outsideDirectory.appendingPathComponent("P")
        try makeImageFolder(parent)
        let watched = parent.appendingPathComponent("W")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try setWatchedFolders(fixture, [watched])
        let recorder = try TrashRecorder(bin: fixture.outsideDirectory.appendingPathComponent("bin"))
        let lib = fixture.servedLibrary()
        let app = app([lib], trashFile: recorder.trash)
        for target in [parent, watched] {
            let bookID = try insertRow(fixture, path: target.path)
            let uri = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)?trash=true"
            #expect(try await status(app, uri, method: .delete) == .forbidden, "\(target.path)")
            #expect(try fixture.db.fetchBook(id: bookID) != nil)
        }
        #expect(recorder.paths.isEmpty)
        #expect(FileManager.default.fileExists(atPath: watched.path))
    }

    /// ライブラリを含むディレクトリ（`.stacknest` の書庫・拡張子の無い配信中の書庫）を指す行はゴミ箱に移さない。
    @Test func trashRefusesDirectoryContainingLibrary() async throws {
        let fixture = try TestLibraryFixture(name: "TrashLib", bookCount: 0)
        let other = try TestLibraryFixture(name: "TrashLibOther", bookCount: 0)
        defer { fixture.cleanup(); other.cleanup() }
        let withPackage = fixture.outsideDirectory.appendingPathComponent("D1")
        try makeImageFolder(withPackage)
        try FileManager.default.createDirectory(
            at: withPackage.appendingPathComponent("sub/Inner.stacknest"), withIntermediateDirectories: true)
        try Data("db".utf8).write(to: withPackage.appendingPathComponent("sub/Inner.stacknest/library.sqlite"))
        // A served library whose bundle directory has no package extension.
        let withServed = fixture.outsideDirectory.appendingPathComponent("D2")
        try makeImageFolder(withServed)
        let plainBundle = withServed.appendingPathComponent("plainbundle")
        try FileManager.default.createDirectory(at: plainBundle, withIntermediateDirectories: true)
        let plainLib = ServedLibrary(uuid: UUID().uuidString, name: "plain", bundleURL: plainBundle,
                                     db: other.db, isLocked: false)

        let recorder = try TrashRecorder(bin: fixture.outsideDirectory.appendingPathComponent("bin"))
        let lib = fixture.servedLibrary()
        let app = app([lib, plainLib], trashFile: recorder.trash)
        for target in [withPackage, withServed] {
            let bookID = try insertRow(fixture, path: target.path)
            let uri = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)?trash=true"
            #expect(try await status(app, uri, method: .delete) == .forbidden, "\(target.path)")
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
        #expect(recorder.paths.isEmpty)
    }

    /// ほかの本を含むディレクトリを指す行はゴミ箱に移さない。
    @Test func trashRefusesDirectoryContainingOtherBooks() async throws {
        let fixture = try TestLibraryFixture(name: "TrashOthers", bookCount: 0)
        defer { fixture.cleanup() }
        let dir = fixture.outsideDirectory.appendingPathComponent("D")
        try makeImageFolder(dir)
        let inner = dir.appendingPathComponent("sub/b.zip")
        try FileManager.default.createDirectory(at: inner.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: inner)
        _ = try insertRow(fixture, path: inner.path)
        let bookID = try insertRow(fixture, path: dir.path)
        let recorder = try TrashRecorder(bin: fixture.outsideDirectory.appendingPathComponent("bin"))
        let lib = fixture.servedLibrary()
        let app = app([lib], trashFile: recorder.trash)
        let uri = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)?trash=true"
        #expect(try await status(app, uri, method: .delete) == .forbidden)
        #expect(recorder.paths.isEmpty)
        #expect(FileManager.default.fileExists(atPath: inner.path))
        #expect(try fixture.db.fetchBook(id: bookID) != nil)
    }

    /// 取り消しのとき、元の場所に（先の無いリンクを含めて）何かがあれば、ゴミ箱の項目を戻さない。
    @Test func restoreLeavesTrashedEntryWhenOriginalLocationIsTaken() async throws {
        let fixture = try TestLibraryFixture(name: "TrashTaken", bookCount: 0)
        defer { fixture.cleanup() }
        let watched = fixture.outsideDirectory.appendingPathComponent("W")
        let file = watched.appendingPathComponent("a.zip")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: file)
        try setWatchedFolders(fixture, [watched])
        let bookID = try insertRow(fixture, path: file.path)
        let recorder = try TrashRecorder(bin: fixture.outsideDirectory.appendingPathComponent("bin"))
        let lib = fixture.servedLibrary()
        let app = app([lib], trashFile: recorder.trash)
        try await app.test(.router) { client in
            let dto = try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)?trash=true", method: .delete,
                headers: [.authorization: "Bearer W"]
            ) { response in
                try JSONDecoder().decode(BookRestoreDTO.self, from: Data(buffer: response.body))
            }
            // Something now occupies the original location: a link with no target.
            try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "missing-target")
            let body = try JSONEncoder().encode([dto])
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/restore", method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { response in
                #expect(response.status == .ok)
            }
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == "missing-target")
        let binEntries = try FileManager.default.contentsOfDirectory(atPath: recorder.bin.path)
        #expect(binEntries.count == 1)
    }

    /// 監視フォルダの設定が読めないときは、ディレクトリをゴミ箱へ移さない（500・動かない）。
    @Test func trashOfDirectoryFailsWhenWatchSettingsAreUnreadable() async throws {
        let fixture = try TestLibraryFixture(name: "TrashBadSettings", bookCount: 0)
        defer { fixture.cleanup() }
        let folder = fixture.outsideDirectory.appendingPathComponent("F")
        try makeImageFolder(folder)
        try fixture.db.setLibrarySetting(key: "watched_folders", value: "not json")
        let bookID = try insertRow(fixture, path: folder.path)
        let recorder = try TrashRecorder(bin: fixture.outsideDirectory.appendingPathComponent("bin"))
        let lib = fixture.servedLibrary()
        let app = app([lib], trashFile: recorder.trash)
        let uri = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)?trash=true"
        #expect(try await status(app, uri, method: .delete) == .internalServerError)
        #expect(recorder.paths.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(try fixture.db.fetchBook(id: bookID) != nil)
    }

    /// 監視フォルダの中のふつうのフォルダ本はゴミ箱に移せる。
    @Test func trashMovesOrdinaryFolderBook() async throws {
        let fixture = try TestLibraryFixture(name: "TrashFolder", bookCount: 0)
        defer { fixture.cleanup() }
        let watched = fixture.outsideDirectory.appendingPathComponent("W")
        let folder = watched.appendingPathComponent("F")
        try makeImageFolder(folder)
        try setWatchedFolders(fixture, [watched])
        let bookID = try insertRow(fixture, path: folder.path)
        let recorder = try TrashRecorder(bin: fixture.outsideDirectory.appendingPathComponent("bin"))
        let lib = fixture.servedLibrary()
        let app = app([lib], trashFile: recorder.trash)
        let uri = "/api/v1/libraries/\(lib.uuid)/books/\(bookID)?trash=true"
        #expect(try await status(app, uri, method: .delete) == .ok)
        #expect(recorder.paths.count == 1)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try fixture.db.fetchBook(id: bookID) == nil)
    }

    // MARK: - duplicate scan

    /// ライブラリのパッケージの中を指す行は、重複スキャンでハッシュを取らない。
    @Test func duplicateScanSkipsRowInsidePackage() async throws {
        let fixture = try TestLibraryFixture(name: "DupPkg", bookCount: 0)
        defer { fixture.cleanup() }
        let inside = fixture.bundleURL.appendingPathComponent("Thumbnails/9/thumbnail.jpg")
        try FileManager.default.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("same bytes".utf8).write(to: inside)
        let copy = fixture.outsideDirectory.appendingPathComponent("copy.jpg")
        try Data("same bytes".utf8).write(to: copy)
        let insideID = try insertRow(fixture, path: inside.path)
        let copyID = try insertRow(fixture, path: copy.path)
        let lib = fixture.servedLibrary()
        let app = app([lib])
        let reply: DuplicateScanReply? = try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/duplicates/scan", method: .post,
                                     headers: [.authorization: "Bearer W"]) { response in
                #expect(response.status == .ok)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try? decoder.decode(DuplicateScanReply.self, from: Data(buffer: response.body))
            }
        }
        #expect(reply?.hashedCount == 0)
        #expect(try fixture.db.fetchBook(id: insideID)?.contentHash == nil)
        #expect(try fixture.db.fetchBook(id: copyID)?.contentHash == nil)
    }

    // MARK: - maintenance

    /// 整合性の簡易検査は、ライブラリのパッケージの中を指す行を開かない（ファイルが無いのと同じに扱う）。
    @Test func integrityScanTreatsRowInsidePackageAsMissing() async throws {
        let fixture = try TestLibraryFixture(name: "IntegrityPkg", bookCount: 0)
        defer { fixture.cleanup() }
        let inside = fixture.bundleURL.appendingPathComponent("Thumbnails/9/thumbnail.jpg")
        try FileManager.default.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("jpg".utf8).write(to: inside)
        let bookID = try insertRow(fixture, path: inside.path)
        let lib = fixture.servedLibrary()
        let app = app([lib])
        let reply: IntegrityScanReply? = try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/integrity/scan", method: .post,
                                     headers: [.authorization: "Bearer W"]) { response in
                #expect(response.status == .ok)
                return try? JSONDecoder().decode(IntegrityScanReply.self, from: Data(buffer: response.body))
            }
        }
        #expect(reply?.missing == 1)
        #expect(try fixture.db.fetchBook(id: bookID)?.pages == nil)
    }
}
