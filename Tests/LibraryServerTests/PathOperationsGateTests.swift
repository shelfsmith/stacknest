// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import StackNestL10n
import LibraryStore
import StackroomFormat
import AppCore
@testable import LibraryServer

/// 口ごとの「ファイルの場所を指定する操作」の旗（`LibraryServerConfig.allowsPathOperations`）と、
/// それを `/me` で知らせる `pathOperationsAllowed`、許されていないときの 403 の形。
/// （HTTP の設定の道が旗の設定値を書き換えないことは、全体の取り込み既定を持つ
/// `ImportConfigEndpointTests` の側で確かめる。）
@Suite("Path operations switch")
struct PathOperationsGateTests {

    private func decodeMe(_ buffer: ByteBuffer) throws -> MeReply {
        try JSONDecoder().decode(MeReply.self, from: Data(buffer: buffer))
    }

    private func makeApp(_ allows: @escaping @Sendable () -> Bool = { false }, useDefault: Bool = false) -> some ApplicationProtocol {
        let config: LibraryServerConfig = useDefault
            ? .init(port: 0, token: "R", editToken: "W")
            : .init(port: 0, token: "R", editToken: "W", allowsPathOperations: allows)
        return LibraryServerCore(config: config, dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
    }

    /// 既定の config では `/me` が「許されていない」と返す。
    @Test func defaultConfigReportsPathOperationsClosed() async throws {
        try await makeApp(useDefault: true).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let me = try decodeMe(response.body)
                #expect(me.pathOperationsAllowed == false)
            }
        }
    }

    /// 旗を開けた config では `/me` が「許されている」と返す。
    @Test func openConfigReportsPathOperationsOpen() async throws {
        try await makeApp({ true }).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let me = try decodeMe(response.body)
                #expect(me.pathOperationsAllowed == true)
            }
        }
    }

    /// 旗は要求ごとに読む: 同じ app のまま値を変えると、次の `/me` に今の値が出る。
    @Test func meReadsSwitchOnEachRequest() async throws {
        let box = SwitchBox()
        try await makeApp({ box.value }).test(.router) { client in
            for expected in [false, true, false] {
                box.value = expected
                try await client.execute(
                    uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer R"]
                ) { response in
                    let me = try decodeMe(response.body)
                    #expect(me.pathOperationsAllowed == expected)
                }
            }
        }
    }

    /// 403 の形: `{"error":{"message","code"}}`、code `path_operations_disabled`、文は要求の言語。
    @Test(arguments: [
        ("en", "File location operations are not allowed in the shared server settings."),
        ("ja", "共有サーバの設定で、ファイルの場所を指定する操作が許可されていません"),
    ])
    func pathOperationsDisabledRendersCodedBody(language: String, message: String) async throws {
        let router = Router()
        router.add(middleware: LanguageMiddleware())
        router.get("gate") { _, _ -> String in throw LibraryServerCore.pathOperationsDisabled() }
        try await Application(router: router).test(.router) { client in
            try await client.execute(uri: "/gate", method: .get, headers: [.acceptLanguage: language]) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                let body = try JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
                #expect(body.error.code == "path_operations_disabled")
                #expect(body.error.message == message)
            }
        }
    }
}

/// 試験で旗の値を要求の間に変えるための箱。
private final class SwitchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// 閉じた口（既定の config）と 127 の口（`enableLocalLibraryControl`）での、ファイルの場所を指定する 4 本の道。
extension PathOperationsGateTests {
@Suite("Path operations on each listener")
struct Listeners {
    private struct Reply { let status: HTTPResponse.Status; let code: String?; let body: Data }

    private func core(_ fixture: TestLibraryFixture, open: Bool = false, local: Bool = false,
                      grants: [Grant]? = nil,
                      onScanNowRequested: (@Sendable (String) -> Void)? = nil) -> LibraryServerCore {
        var provider: (@Sendable () -> [Grant])?
        if let grants { provider = { grants } }
        return LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: true,
                          grantsProvider: provider, onScanNowRequested: onScanNowRequested,
                          enableLocalLibraryControl: local, allowsPathOperations: { open }),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()]))
    }

    private func send(_ app: some ApplicationProtocol, _ method: HTTPRequest.Method, _ uri: String,
                      body: Data? = nil, token: String = "W") async throws -> Reply {
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1\(uri)", method: method,
                headers: [.authorization: "Bearer \(token)", .contentType: "application/json"],
                body: body.map { ByteBuffer(bytes: Array($0)) }
            ) { response in
                let data = Data(buffer: response.body)
                let code = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: data).error.code
                return Reply(status: response.status, code: code, body: data)
            }
        }
    }

    private func pngFile(in dir: URL, name: String = "page.png") throws -> URL {
        let b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(base64Encoded: b64)!.write(to: url)
        return url
    }

    private func storeWatched(_ fixture: TestLibraryFixture, _ folders: [WatchedFolder]) throws {
        let data = try JSONEncoder().encode(folders)
        try fixture.db.setLibrarySetting(key: "watched_folders", value: String(decoding: data, as: UTF8.self))
    }

    private func storedWatched(_ fixture: TestLibraryFixture) throws -> String? {
        try fixture.db.getLibrarySetting(key: "watched_folders")
    }

    private func watchBody(_ folders: [WatchedFolderDTO]) throws -> Data {
        try JSONEncoder().encode(WatchConfigDTO(enabled: true, folders: folders))
    }

    // MARK: - 閉じた口

    @Test func closedListenerRejectsAddingBooks() async throws {
        let fx = try TestLibraryFixture(name: "ClosedAdd", bookCount: 2); defer { fx.cleanup() }
        let png = try pngFile(in: fx.outsideDirectory)
        let uuid = fx.servedLibrary().uuid
        let reply = try await send(core(fx).buildApplication(), .post, "/libraries/\(uuid)/books",
                                   body: try JSONEncoder().encode(AddBooksRequestDTO(paths: [png.path])))
        #expect(reply.status == .forbidden)
        #expect(reply.code == "path_operations_disabled")
        #expect(try fx.db.fetchAllBooks().count == 2)
    }

    @Test func scopedAdminCannotAddOnClosedListener() async throws {
        let fx = try TestLibraryFixture(name: "ClosedScopedAdd", bookCount: 0); defer { fx.cleanup() }
        let uuid = fx.servedLibrary().uuid
        let grant = Grant(id: "g", label: "scoped", token: "SCOPED", tier: .admin,
                          scope: .libraries([uuid]), createdAt: Date(timeIntervalSince1970: 0))
        let png = try pngFile(in: fx.outsideDirectory)
        let reply = try await send(core(fx, grants: [grant]).buildApplication(), .post, "/libraries/\(uuid)/books",
                                   body: try JSONEncoder().encode(AddBooksRequestDTO(paths: [png.path])),
                                   token: "SCOPED")
        #expect(reply.status == .forbidden)
        #expect(reply.code == "path_operations_disabled")
        #expect(try fx.db.fetchAllBooks().isEmpty)
    }

    @Test func closedListenerRejectsRelink() async throws {
        let fx = try TestLibraryFixture(name: "ClosedRelink", bookCount: 0); defer { fx.cleanup() }
        let oldPath = fx.outsideDirectory.appendingPathComponent("old.zip").path
        let id = try fx.db.insertBookReturningID(BookRecord(id: 0, title: "B", path: oldPath, dateAdded: Date()))
        let target = try fx.copyFixtureZipOutside(named: "three_pages")
        let uuid = fx.servedLibrary().uuid
        let reply = try await send(core(fx).buildApplication(), .post, "/libraries/\(uuid)/books/\(id)/relink",
                                   body: try JSONEncoder().encode(RelinkRequest(newPath: target.path)))
        #expect(reply.status == .forbidden)
        #expect(reply.code == "path_operations_disabled")
        #expect(try fx.db.fetchBook(id: id)?.path == oldPath)
    }

    @Test func closedListenerRejectsNewWatchFolder() async throws {
        let fx = try TestLibraryFixture(name: "ClosedWatchNew", bookCount: 0); defer { fx.cleanup() }
        try storeWatched(fx, [WatchedFolder(id: "f1", path: "/tmp/wc-closed-f1", enabled: true)])
        let before = try storedWatched(fx)
        let dir = fx.outsideDirectory.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let uuid = fx.servedLibrary().uuid
        let body = try watchBody([WatchedFolderDTO(id: "f1", path: "/tmp/wc-closed-f1", enabled: true),
                                  WatchedFolderDTO(id: "f2", path: dir.path, enabled: true)])
        let reply = try await send(core(fx).buildApplication(), .put, "/libraries/\(uuid)/watch-config", body: body)
        #expect(reply.status == .forbidden)
        #expect(reply.code == "path_operations_disabled")
        #expect(try storedWatched(fx) == before)
    }

    @Test func closedListenerRejectsChangedWatchFolderPath() async throws {
        let fx = try TestLibraryFixture(name: "ClosedWatchChange", bookCount: 0); defer { fx.cleanup() }
        let original = fx.outsideDirectory.appendingPathComponent("a")
        let other = fx.outsideDirectory.appendingPathComponent("b")
        for d in [original, other] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try storeWatched(fx, [WatchedFolder(id: "f1", path: original.path, enabled: true, baseline: ["/x/a.zip"])])
        let before = try storedWatched(fx)
        let uuid = fx.servedLibrary().uuid
        let body = try watchBody([WatchedFolderDTO(id: "f1", path: other.path, enabled: true)])
        let reply = try await send(core(fx).buildApplication(), .put, "/libraries/\(uuid)/watch-config", body: body)
        #expect(reply.status == .forbidden)
        #expect(reply.code == "path_operations_disabled")
        #expect(try storedWatched(fx) == before)
    }

    @Test func closedListenerAllowsWatchToggle() async throws {
        let fx = try TestLibraryFixture(name: "ClosedWatchToggle", bookCount: 0); defer { fx.cleanup() }
        try storeWatched(fx, [WatchedFolder(id: "f1", path: "/tmp/wc-closed-toggle", enabled: true, baseline: ["/x/a.zip"])])
        let uuid = fx.servedLibrary().uuid
        let body = try watchBody([WatchedFolderDTO(id: "f1", path: "/tmp/wc-closed-toggle", enabled: false,
                                                   subfolderMode: .recurse)])
        let reply = try await send(core(fx).buildApplication(), .put, "/libraries/\(uuid)/watch-config", body: body)
        #expect(reply.status == .ok)
        let dto = try JSONDecoder().decode(WatchConfigDTO.self, from: reply.body)
        #expect(dto.folders.first?.enabled == false)
        #expect(dto.folders.first?.subfolderMode == .recurse)
        #expect(dto.folders.first?.baseline == ["/x/a.zip"])
    }

    @Test func closedListenerAllowsRemovingWatchFolder() async throws {
        let fx = try TestLibraryFixture(name: "ClosedWatchRemove", bookCount: 0); defer { fx.cleanup() }
        try storeWatched(fx, [WatchedFolder(id: "f1", path: "/tmp/wc-closed-r1", enabled: true),
                              WatchedFolder(id: "f2", path: "/tmp/wc-closed-r2", enabled: true)])
        let uuid = fx.servedLibrary().uuid
        let body = try watchBody([WatchedFolderDTO(id: "f2", path: "/tmp/wc-closed-r2", enabled: true)])
        let reply = try await send(core(fx).buildApplication(), .put, "/libraries/\(uuid)/watch-config", body: body)
        #expect(reply.status == .ok)
        let dto = try JSONDecoder().decode(WatchConfigDTO.self, from: reply.body)
        #expect(dto.folders.map(\.id) == ["f2"])
    }

    @Test func closedListenerRestoresWithServerRecord() async throws {
        let fx = try TestLibraryFixture(name: "ClosedRestore", bookCount: 0); defer { fx.cleanup() }
        let id = try fx.addRealBookOutside(zipFixtureNamed: "three_pages")
        let path = try #require(try fx.db.fetchBook(id: id)?.path)
        let uuid = fx.servedLibrary().uuid
        let app = core(fx).buildApplication()
        let deleted = try await send(app, .delete, "/libraries/\(uuid)/books/\(id)")
        #expect(deleted.status == .ok)
        // The path in the body is ignored when the server has a record.
        var dto = try JSONDecoder().decode(BookRestoreDTO.self, from: deleted.body)
        dto.path = fx.outsideDirectory.appendingPathComponent("other.zip").path
        let restore = try await send(app, .post, "/libraries/\(uuid)/books/restore", body: try JSONEncoder().encode([dto]))
        #expect(restore.status == .ok)
        let result = try JSONDecoder().decode(RestoreResultDTO.self, from: restore.body)
        #expect(result.restoredIDs == [id])
        #expect(try fx.db.fetchBook(id: id)?.path == path)
    }

    @Test func closedListenerKeepsStoredWatchPathBytes() async throws {
        let fx = try TestLibraryFixture(name: "ClosedWatchBytes", bookCount: 0); defer { fx.cleanup() }
        let composed = fx.outsideDirectory.path + "/caf\u{E9}"
        let decomposed = fx.outsideDirectory.path + "/cafe\u{301}"
        #expect(composed == decomposed)   // equal as String, different bytes
        #expect(!composed.utf8.elementsEqual(decomposed.utf8))
        try FileManager.default.createDirectory(atPath: composed, withIntermediateDirectories: true)
        try storeWatched(fx, [WatchedFolder(id: "f1", path: composed, enabled: true)])
        let before = try #require(try storedWatched(fx))
        let uuid = fx.servedLibrary().uuid
        let body = try watchBody([WatchedFolderDTO(id: "f1", path: decomposed, enabled: false)])
        let reply = try await send(core(fx).buildApplication(), .put, "/libraries/\(uuid)/watch-config", body: body)
        #expect(reply.status == .forbidden)
        #expect(reply.code == "path_operations_disabled")
        let after = try #require(try storedWatched(fx))
        #expect(after.utf8.elementsEqual(before.utf8))
    }

    @Test func closedListenerAllowsScanNowAndImportExisting() async throws {
        let fx = try TestLibraryFixture(name: "ClosedScan", bookCount: 0); defer { fx.cleanup() }
        try storeWatched(fx, [WatchedFolder(id: "f1", path: "/tmp/wc-closed-scan", enabled: true, baseline: ["/x/a.zip"])])
        let uuid = fx.servedLibrary().uuid
        let app = core(fx, onScanNowRequested: { _ in }).buildApplication()
        let scan = try await send(app, .post, "/libraries/\(uuid)/watch/scan-now")
        #expect(scan.status == .noContent)
        let existing = try await send(app, .post, "/libraries/\(uuid)/watch/import-existing",
                                      body: try JSONEncoder().encode(ImportExistingRequest(folderID: "f1")))
        #expect(existing.status == .noContent)
    }

    @Test func restoreWithoutServerRecordSkipsRowWithPath() async throws {
        let fx = try TestLibraryFixture(name: "ClosedRestoreNoRecord", bookCount: 0); defer { fx.cleanup() }
        let id = try fx.addRealBookOutside(zipFixtureNamed: "three_pages")
        let uuid = fx.servedLibrary().uuid
        let deleted = try await send(core(fx).buildApplication(), .delete, "/libraries/\(uuid)/books/\(id)")
        #expect(deleted.status == .ok)
        let dto = try JSONDecoder().decode(BookRestoreDTO.self, from: deleted.body)
        #expect(dto.path != nil)
        // A new core has no record of the deletion.
        let restore = try await send(core(fx).buildApplication(), .post, "/libraries/\(uuid)/books/restore",
                                     body: try JSONEncoder().encode([dto]))
        #expect(restore.status == .ok)
        let result = try JSONDecoder().decode(RestoreResultDTO.self, from: restore.body)
        #expect(result.restored == 0)
        #expect(result.restoredIDs.isEmpty)
        #expect(try fx.db.fetchBook(id: id) == nil)
    }

    @Test func restoreWithoutPathStillRestoresRow() async throws {
        let fx = try TestLibraryFixture(name: "ClosedRestoreNoPath", bookCount: 1); defer { fx.cleanup() }
        let uuid = fx.servedLibrary().uuid
        let deleted = try await send(core(fx).buildApplication(), .delete, "/libraries/\(uuid)/books/1")
        let dto = try JSONDecoder().decode(BookRestoreDTO.self, from: deleted.body)
        #expect(dto.path == nil)
        let restore = try await send(core(fx).buildApplication(), .post, "/libraries/\(uuid)/books/restore",
                                     body: try JSONEncoder().encode([dto]))
        let result = try JSONDecoder().decode(RestoreResultDTO.self, from: restore.body)
        #expect(result.restoredIDs == [1])
        #expect(try fx.db.fetchBook(id: 1) != nil)
    }

    // MARK: - 127 の口（開いた旗）

    @Test func localListenerRelinksOutsideRoots() async throws {
        let fx = try TestLibraryFixture(name: "LocalRelink", bookCount: 0); defer { fx.cleanup() }
        let oldPath = fx.outsideDirectory.appendingPathComponent("a/old.zip").path
        let id = try fx.db.insertBookReturningID(BookRecord(id: 0, title: "B", path: oldPath, dateAdded: Date()))
        let newDir = fx.outsideDirectory.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let target = newDir.appendingPathComponent("new.zip")
        try FileManager.default.copyItem(at: try fx.copyFixtureZipOutside(named: "three_pages"), to: target)
        let uuid = fx.servedLibrary().uuid
        let reply = try await send(core(fx, open: true, local: true).buildApplication(), .post,
                                   "/libraries/\(uuid)/books/\(id)/relink",
                                   body: try JSONEncoder().encode(RelinkRequest(newPath: target.path)))
        #expect(reply.status == .noContent)
        #expect(try fx.db.fetchBook(id: id)?.path == target.path)
    }

    @Test func localListenerRejectsRelinkIntoPackage() async throws {
        let fx = try TestLibraryFixture(name: "LocalRelinkPackage", bookCount: 0); defer { fx.cleanup() }
        let oldPath = fx.outsideDirectory.appendingPathComponent("old.zip").path
        let id = try fx.db.insertBookReturningID(BookRecord(id: 0, title: "B", path: oldPath, dateAdded: Date()))
        try fx.addLargeCover(bookID: id)
        let image = fx.bundleURL.appendingPathComponent("Thumbnails/\(id)/thumbnail.jpg")
        let uuid = fx.servedLibrary().uuid
        let reply = try await send(core(fx, open: true, local: true).buildApplication(), .post,
                                   "/libraries/\(uuid)/books/\(id)/relink",
                                   body: try JSONEncoder().encode(RelinkRequest(newPath: image.path)))
        #expect(reply.status == .forbidden)
        #expect(try fx.db.fetchBook(id: id)?.path == oldPath)
    }

    @Test func localListenerRestoresWithoutRecordOutsideRoots() async throws {
        let fx = try TestLibraryFixture(name: "LocalRestore", bookCount: 0); defer { fx.cleanup() }
        let outside = fx.outsideDirectory.appendingPathComponent("anywhere/gone.zip").path
        let inside = fx.bundleURL.appendingPathComponent("library.sqlite").path
        let dotted = fx.outsideDirectory.path + "/anywhere/../dotted.zip"
        let rows = [(600, outside), (601, inside), (602, dotted)].map { id, path in
            BookRestoreDTO(
                id: id, title: "R", author: nil, genre: nil, path: path,
                dateAdded: Date().timeIntervalSince1970, playDate: nil,
                bookType: 0, fileType: 2, pages: nil, rating: 0, unseen: false,
                keywordA: nil, keywordB: nil, keywordC: nil,
                neta: nil, memo: nil, series: nil, volume: nil,
                coverImageName: nil, hasCover: false)
        }
        let uuid = fx.servedLibrary().uuid
        let reply = try await send(core(fx, open: true, local: true).buildApplication(), .post,
                                   "/libraries/\(uuid)/books/restore", body: try JSONEncoder().encode(rows))
        let result = try JSONDecoder().decode(RestoreResultDTO.self, from: reply.body)
        #expect(result.restoredIDs == [600, 601, 602])
        #expect(try fx.db.fetchBook(id: 600)?.path == outside)
        #expect(try fx.db.fetchBook(id: 601)?.path == nil)
        #expect(try fx.db.fetchBook(id: 602)?.path == nil)
    }

    @Test func localListenerRestoreStillChecksTypeOfExistingFile() async throws {
        let fx = try TestLibraryFixture(name: "LocalRestoreType", bookCount: 0); defer { fx.cleanup() }
        let text = fx.outsideDirectory.appendingPathComponent("anywhere/notes")
        try FileManager.default.createDirectory(at: text.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("plain text".utf8).write(to: text)
        let row = BookRestoreDTO(
            id: 610, title: "R", author: nil, genre: nil, path: text.path,
            dateAdded: Date().timeIntervalSince1970, playDate: nil,
            bookType: 0, fileType: 2, pages: nil, rating: 0, unseen: false,
            keywordA: nil, keywordB: nil, keywordC: nil,
            neta: nil, memo: nil, series: nil, volume: nil,
            coverImageName: nil, hasCover: false)
        let uuid = fx.servedLibrary().uuid
        let reply = try await send(core(fx, open: true, local: true).buildApplication(), .post,
                                   "/libraries/\(uuid)/books/restore", body: try JSONEncoder().encode([row]))
        let result = try JSONDecoder().decode(RestoreResultDTO.self, from: reply.body)
        #expect(result.restoredIDs == [610])
        #expect(try fx.db.fetchBook(id: 610)?.path == nil)
    }

    @Test func localListenerAddsBooks() async throws {
        let fx = try TestLibraryFixture(name: "LocalAdd", bookCount: 0); defer { fx.cleanup() }
        let png = try pngFile(in: fx.outsideDirectory)
        let uuid = fx.servedLibrary().uuid
        let reply = try await send(core(fx, open: true, local: true).buildApplication(), .post,
                                   "/libraries/\(uuid)/books",
                                   body: try JSONEncoder().encode(AddBooksRequestDTO(paths: [png.path])))
        #expect(reply.status == .ok)
        #expect(try fx.db.fetchAllBooks().count == 1)
    }
}
}
