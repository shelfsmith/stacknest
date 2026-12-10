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

@Suite("POST /books/:id/relink endpoint")
struct RelinkEndpointTests {

    private func makeApp(fixture: TestLibraryFixture) -> some ApplicationProtocol {
        LibraryServerCore(
            config: fixture.openConfig(adminTier: true),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()])
        ).buildApplication()
    }

    /// relink → path 更新＋contentHash が NULL 化。
    /// 本と差し替え先はバンドルの外の同じディレクトリに置く（差し替え先は実在する zip）。
    @Test func relinkUpdatesPathAndClearsHash() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkOK", bookCount: 0)
        defer { fixture.cleanup() }
        let oldPath = try fixture.copyFixtureZipOutside(named: "three_pages", as: "path.zip").path
        // path 付きの本を挿入し、content_hash を別途セットする（BookRecord に hash フィールドはない）。
        let bookID = try fixture.db.insertBookReturningID(BookRecord(
            id: 0, title: "Relinkable", path: oldPath, dateAdded: Date()
        ))
        try fixture.db.updateBookContentHash(id: bookID, hash: "deadbeef", size: 123, mtime: 456)
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)
        let newPath = try fixture.copyFixtureZipOutside(named: "three_pages", as: "new-path.zip").path
        let body = try JSONEncoder().encode(RelinkRequest(newPath: newPath))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/relink",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .noContent) }
        }
        let updated = try fixture.db.fetchBook(id: bookID)
        #expect(updated?.path == newPath)
        #expect(updated?.contentHash == nil)
    }

    // MARK: - 差し替え先の判定（開いた共有の口・admin）

    /// relink を送り、状態を返す。
    private func relink(_ app: some ApplicationProtocol, lib: ServedLibrary, bookID: Int, to newPath: String,
                        token: String = "W") async throws -> HTTPResponse.Status {
        let body = try JSONEncoder().encode(RelinkRequest(newPath: newPath))
        return try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/relink",
                method: .post,
                headers: [.authorization: "Bearer \(token)", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in resp.status }
        }
    }

    /// 小さい画像のファイルを書く（フォルダ本・画像の本の中身）。
    private func writeImage(_ url: URL) throws {
        let b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(base64Encoded: b64)!.write(to: url)
    }

    /// 監視フォルダを保存する。
    private func setWatchedFolders(_ fixture: TestLibraryFixture, _ paths: [URL]) throws {
        let folders = paths.enumerated().map { WatchedFolder(id: "w\($0.offset)", path: $0.element.path, enabled: true) }
        let data = try JSONEncoder().encode(folders)
        try fixture.db.setLibrarySetting(key: "watched_folders", value: String(decoding: data, as: UTF8.self))
    }

    /// 本を登録する。ファイルが無ければ zip を置く（本の親がルートになるのは、ファイルが実在するときだけ）。
    private func insertBook(_ fixture: TestLibraryFixture, path: URL) throws -> Int {
        if (try? FileManager.default.attributesOfItem(atPath: path.path)) == nil {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages", as: "seed.zip"), to: path)
        }
        return try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "Relinkable", path: path.path, dateAdded: Date()))
    }

    /// どのルートの下にもない場所（本の親でも監視フォルダでもない）の zip へは 403。DB は変わらない。
    @Test func relinkOutsideRootsIsRejected() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkOutsideRoots", bookCount: 0)
        defer { fixture.cleanup() }
        let oldURL = fixture.outsideDirectory.appendingPathComponent("books/path.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        let target = try fixture.copyFixtureZipOutside(named: "three_pages", as: "elsewhere.zip")
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: target.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
    }

    /// edit の鍵では、開いた口でも再リンクできない（admin の操作）。
    @Test func relinkRequiresAdmin() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkAdmin", bookCount: 0)
        defer { fixture.cleanup() }
        let oldURL = fixture.outsideDirectory.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        let target = try fixture.copyFixtureZipOutside(named: "three_pages")
        let app = LibraryServerCore(
            config: fixture.openConfig(adminTier: false),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        #expect(try await relink(app, lib: lib, bookID: bookID, to: target.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
    }

    /// ルート（本の親のディレクトリ）そのものへは付け替えない。ディレクトリはフォルダ本として扱える形にしてある。
    @Test func relinkRejectsRootItself() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkRootItself", bookCount: 0)
        defer { fixture.cleanup() }
        let dir = fixture.outsideDirectory.appendingPathComponent("shelf")
        try writeImage(dir.appendingPathComponent("p1.png"))
        let bookID = try insertBook(fixture, path: dir.appendingPathComponent("a.zip"))
        let lib = fixture.servedLibrary()
        #expect(BookFileGuard.isFolderBook(try #require(BookFileGuard.resolved(dir.path))))
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: dir.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == dir.appendingPathComponent("a.zip").path)
    }

    /// 監視フォルダ W の中の本を、W そのものへも W の親へも付け替えられない（どちらもフォルダ本の形）。
    /// 同じ W の中の別の zip へは付け替えられる（準備が正しいことの確かめ）。
    @Test func relinkCannotClimbAboveRoots() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkClimb", bookCount: 0)
        defer { fixture.cleanup() }
        let parent = fixture.outsideDirectory.appendingPathComponent("parent")
        let watched = parent.appendingPathComponent("W")
        try writeImage(parent.appendingPathComponent("p1.png"))
        try writeImage(watched.appendingPathComponent("p1.png"))
        try setWatchedFolders(fixture, [watched])
        let bookURL = watched.appendingPathComponent("a.zip")
        try FileManager.default.copyItem(
            at: try fixture.copyFixtureZipOutside(named: "three_pages", as: "src.zip"), to: bookURL)
        let bookID = try insertBook(fixture, path: bookURL)
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        #expect(try await relink(app, lib: lib, bookID: bookID, to: watched.path) == .forbidden)
        #expect(try await relink(app, lib: lib, bookID: bookID, to: parent.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == bookURL.path)

        let sibling = watched.appendingPathComponent("b.zip")
        try FileManager.default.copyItem(at: bookURL, to: sibling)
        #expect(try await relink(app, lib: lib, bookID: bookID, to: sibling.path) == .noContent)
    }

    /// ライブラリのパッケージの中は、ルートの下で本として読める形でも付け替えない:
    /// 配信中のバンドルの画像・`library.sqlite`・綴りの大文字を変えたもの・開いていない別の `.stacknest` の画像。
    @Test func relinkRejectsLibraryPackageContents() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkPackage", bookCount: 0)
        defer { fixture.cleanup() }
        // A book whose parent is the bundle makes the bundle a root, so only the package rule can reject.
        let bundleBookID = try insertBook(fixture, path: fixture.bundleURL.appendingPathComponent("old.zip"))
        try fixture.addLargeCover(bookID: bundleBookID)
        let bundleImage = fixture.bundleURL.appendingPathComponent("Thumbnails/\(bundleBookID)/thumbnail.jpg")
        let sqlite = fixture.bundleURL.appendingPathComponent("library.sqlite")
        let upper = URL(fileURLWithPath: fixture.bundleURL.path.uppercased()).appendingPathComponent("LIBRARY.SQLITE")
        // A watched folder holding an unopened library package.
        let watched = fixture.outsideDirectory.appendingPathComponent("W")
        let other = watched.appendingPathComponent("Other.stacknest/Thumbnails/1/thumbnail.png")
        try writeImage(other)
        try setWatchedFolders(fixture, [watched])
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        for target in [bundleImage.path, sqlite.path, upper.path, other.path] {
            #expect(try await relink(app, lib: lib, bookID: bundleBookID, to: target) == .forbidden, "\(target)")
        }
        #expect(try fixture.db.fetchBook(id: bundleBookID)?.path == fixture.bundleURL.appendingPathComponent("old.zip").path)

        // An image directly in the watched folder is accepted (the setup is otherwise valid).
        let plain = watched.appendingPathComponent("plain.png")
        try writeImage(plain)
        #expect(try await relink(app, lib: lib, bookID: bundleBookID, to: plain.path) == .noContent)
    }

    /// 実在しない場所へは付け替えない。
    @Test func relinkRejectsNonexistentTarget() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkMissing", bookCount: 0)
        defer { fixture.cleanup() }
        let oldURL = fixture.outsideDirectory.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        let missing = fixture.outsideDirectory.appendingPathComponent("missing.zip")
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: missing.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
    }

    /// 本として読めないファイル（拡張子なしの文章）へは付け替えない。
    @Test func relinkRejectsUnreadableFile() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkUnreadable", bookCount: 0)
        defer { fixture.cleanup() }
        let oldURL = fixture.outsideDirectory.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        let text = fixture.outsideDirectory.appendingPathComponent("notes")
        try Data("plain text".utf8).write(to: text)
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: text.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
    }

    /// 拡張子の無い zip は中身で本と分かるので付け替えられる。
    @Test func relinkAcceptsArchiveWithoutExtension() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkBareZip", bookCount: 0)
        defer { fixture.cleanup() }
        let oldURL = fixture.outsideDirectory.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        let bare = try fixture.copyFixtureZipOutside(named: "three_pages", as: "archive")
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: bare.path) == .noContent)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == bare.path)
    }

    /// 1 冊だけのディレクトリ（監視フォルダの外）で、同じディレクトリの別名の zip へ付け替えられる。
    @Test func relinkWithinSingleBookFolderSucceeds() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkSolo", bookCount: 0)
        defer { fixture.cleanup() }
        let dir = fixture.outsideDirectory.appendingPathComponent("solo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let current = dir.appendingPathComponent("a.zip")
        try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: current)
        let bookID = try insertBook(fixture, path: current)
        let lib = fixture.servedLibrary()
        let renamed = dir.appendingPathComponent("b.zip")
        try FileManager.default.copyItem(at: current, to: renamed)
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: renamed.path) == .noContent)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == renamed.path)
    }

    /// DB には送られた綴りのまま書く（実体の綴りに解いた値ではない）。
    @Test func relinkStoresUnresolvedPath() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkSpelling", bookCount: 0)
        defer { fixture.cleanup() }
        let oldURL = fixture.outsideDirectory.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        let target = try fixture.copyFixtureZipOutside(named: "three_pages")
        // The temporary directory is spelled through a link (/var → /private/var), so the sent
        // spelling differs from its resolved form.
        let spelled = target.path
        #expect(try #require(BookFileGuard.resolved(spelled)).path != spelled)
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: spelled) == .noContent)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == spelled)
    }

    /// 不在 ID → 404。
    @Test func relinkNonExistentReturns404() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkNotFound", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: 9999, to: "/x.zip") == .notFound)
    }

    /// 空パス → 400。
    @Test func relinkEmptyPathReturns400() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkEmpty", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: 1, to: "") == .badRequest)
    }

    /// ルートの中のリンクを通る場所は、リンクの先の実体で判定する（実体がルートの外なら 403）。
    @Test func relinkThroughLinkIsJudgedByItsTarget() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkSymlink", bookCount: 0)
        defer { fixture.cleanup() }
        let rootDir = fixture.outsideDirectory.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let oldURL = rootDir.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()

        // A readable book outside every root, reached through a link placed inside the root.
        let elsewhere = fixture.outsideDirectory.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: elsewhere.appendingPathComponent("b.zip"))
        let link = rootDir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)

        let viaLink = link.appendingPathComponent("b.zip").path
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: viaLink) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
    }

    /// 相対パスは受け付けない（絶対パスのみ）。
    @Test func relinkWithRelativePathIsForbidden() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkRelative", bookCount: 0)
        defer { fixture.cleanup() }
        let oldURL = fixture.outsideDirectory.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: "relative/b.zip") == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
    }

    /// R トークン → 403。
    @Test func relinkWithReadTokenForbidden() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkForbidden", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: 1, to: "/x.zip", token: "R") == .forbidden)
    }

    /// 配信中の別の書庫のバンドル（拡張子の無いディレクトリ）の中も、パッケージとして断る。
    @Test func relinkRejectsServedBundleWithoutPackageExtension() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkServedPlain", bookCount: 0)
        defer { fixture.cleanup() }
        let watched = fixture.outsideDirectory.appendingPathComponent("W")
        let plainBundle = watched.appendingPathComponent("plain-bundle")
        let image = plainBundle.appendingPathComponent("page.png")
        try writeImage(image)
        try setWatchedFolders(fixture, [watched])
        let oldURL = fixture.outsideDirectory.appendingPathComponent("old.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let lib = fixture.servedLibrary()
        let other = ServedLibrary(uuid: UUID().uuidString, name: "plain", bundleURL: plainBundle,
                                  db: fixture.db, isLocked: false)
        let app = LibraryServerCore(
            config: fixture.openConfig(adminTier: true),
            dataSource: StaticLibraryDataSource(libraries: [lib, other])
        ).buildApplication()
        #expect(try await relink(app, lib: lib, bookID: bookID, to: image.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
        // Served only as this library, the same image is accepted.
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: image.path) == .noContent)
    }

    /// 最後の構成要素がリンクの場所へ付け替えても、ルートはリンクの先の親のまま（リンクのあるディレクトリは
    /// ルートにならない）: リンクの綴りの付け替えは 204、その後そのディレクトリの別のファイルへは 403。
    @Test func relinkThroughLinkDoesNotAddLinkDirectoryAsRoot() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkLinkRoot", bookCount: 0)
        defer { fixture.cleanup() }
        let root = fixture.outsideDirectory.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let src = try fixture.copyFixtureZipOutside(named: "three_pages")
        let current = root.appendingPathComponent("a.zip")
        try FileManager.default.copyItem(at: src, to: current)
        try FileManager.default.copyItem(at: src, to: root.appendingPathComponent("b.zip"))
        let bookID = try insertBook(fixture, path: current)
        let other = fixture.outsideDirectory.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let link = other.appendingPathComponent("L.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("b.zip"))
        let sibling = other.appendingPathComponent("sibling.zip")
        try FileManager.default.copyItem(at: src, to: sibling)
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        #expect(try await relink(app, lib: lib, bookID: bookID, to: link.path) == .noContent)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == link.path)
        #expect(try await relink(app, lib: lib, bookID: bookID, to: sibling.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == link.path)
    }

    /// ルートになるのはファイルが実在する本の親だけ: 1 冊だけのディレクトリで本のファイルが無くなると、
    /// そのディレクトリ（監視フォルダの外）はルートでなくなり、同じディレクトリへの付け替えは 403。
    @Test func relinkFromMissingLoneBookOutsideRootsIsRejected() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkMissingLone", bookCount: 0)
        defer { fixture.cleanup() }
        let dir = fixture.outsideDirectory.appendingPathComponent("solo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let gone = dir.appendingPathComponent("a.zip").path
        let bookID = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "B", path: gone, dateAdded: Date()))
        let target = dir.appendingPathComponent("b.zip")
        try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: target)
        let lib = fixture.servedLibrary()
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: target.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == gone)
    }

    /// リンクの綴りで付け替えた後にリンクの先が無くなっても、リンクのあるディレクトリはルートにならない。
    @Test func relinkThroughLinkWithMissingTargetDoesNotAddRoot() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkDanglingRoot", bookCount: 0)
        defer { fixture.cleanup() }
        let root = fixture.outsideDirectory.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let src = try fixture.copyFixtureZipOutside(named: "three_pages")
        let current = root.appendingPathComponent("a.zip")
        try FileManager.default.copyItem(at: src, to: current)
        let linkTarget = root.appendingPathComponent("b.zip")
        try FileManager.default.copyItem(at: src, to: linkTarget)
        let bookID = try insertBook(fixture, path: current)
        let other = fixture.outsideDirectory.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let link = other.appendingPathComponent("L.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: linkTarget)
        let sibling = other.appendingPathComponent("sibling.zip")
        try FileManager.default.copyItem(at: src, to: sibling)
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        #expect(try await relink(app, lib: lib, bookID: bookID, to: link.path) == .noContent)
        try FileManager.default.removeItem(at: linkTarget)
        #expect(try await relink(app, lib: lib, bookID: bookID, to: sibling.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == link.path)
    }

    /// `.`・`..` の構成要素を含む綴りは、解けば受け付けられる場所でも 403（共有の口・127 の口の両方）。
    @Test func relinkRejectsParentReferenceComponents() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkDots", bookCount: 0)
        defer { fixture.cleanup() }
        let dir = fixture.outsideDirectory.appendingPathComponent("shelf")
        let oldURL = dir.appendingPathComponent("a.zip")
        let bookID = try insertBook(fixture, path: oldURL)
        let target = dir.appendingPathComponent("b.zip")
        try FileManager.default.copyItem(at: try fixture.copyFixtureZipOutside(named: "three_pages"), to: target)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let lib = fixture.servedLibrary()
        let local = LibraryServerCore(
            config: { var c = fixture.openConfig(adminTier: true); c.enableLocalLibraryControl = true; return c }(),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        for spelled in [dir.path + "/sub/../b.zip", dir.path + "/./b.zip"] {
            #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: spelled) == .forbidden)
            #expect(try await relink(local, lib: lib, bookID: bookID, to: spelled) == .forbidden)
        }
        #expect(try fixture.db.fetchBook(id: bookID)?.path == oldURL.path)
        // The canonical spelling of the same file is accepted.
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: target.path) == .noContent)
    }

    /// 保存した綴りが「リンクの後ろに `..`」の形でリンクの先が無くなったとき、字面で畳んだ先のディレクトリは
    /// ルートにならない（OS が綴り全体を解けない本はルートを作らない）。
    @Test func storedLinkParentSpellingDoesNotAddRootAfterTargetIsGone() async throws {
        let fixture = try TestLibraryFixture(name: "RelinkLinkDots", bookCount: 0)
        defer { fixture.cleanup() }
        let src = try fixture.copyFixtureZipOutside(named: "three_pages")
        let rDir = fixture.outsideDirectory.appendingPathComponent("R")
        let rSub = rDir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: rSub, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: src, to: rDir.appendingPathComponent("y.zip"))
        let xDir = fixture.outsideDirectory.appendingPathComponent("X")
        try FileManager.default.createDirectory(at: xDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: xDir.appendingPathComponent("L"), withDestinationURL: rSub)
        try FileManager.default.copyItem(at: src, to: xDir.appendingPathComponent("y.zip"))
        let sibling = xDir.appendingPathComponent("sibling.zip")
        try FileManager.default.copyItem(at: src, to: sibling)
        // A row stored with the link-then-parent spelling (seeded directly).
        let stored = xDir.path + "/L/../y.zip"
        let bookID = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "B", path: stored, dateAdded: Date()))
        try FileManager.default.removeItem(at: rSub)
        let lib = fixture.servedLibrary()
        #expect(try await relink(makeApp(fixture: fixture), lib: lib, bookID: bookID, to: sibling.path) == .forbidden)
        #expect(try fixture.db.fetchBook(id: bookID)?.path == stored)
    }
}
