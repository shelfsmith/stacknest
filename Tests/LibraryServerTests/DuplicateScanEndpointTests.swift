// SPDX-License-Identifier: MIT
import Testing
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
import StackroomFormat
@testable import LibraryServer

@Suite("POST /duplicates/scan endpoint")
struct DuplicateScanEndpointTests {
    // MARK: - helpers

    private func makeApp(fixture: TestLibraryFixture, adminTier: Bool = false) -> some ApplicationProtocol {
        LibraryServerCore(
            config: fixture.openConfig(adminTier: adminTier),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()])
        ).buildApplication()
    }

    /// 1x1 ピクセルの PNG データ（base64 decode 済み）。AddBooksEndpointTests と同一バイト列。
    private func minimalPNG() -> Data {
        let b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        return Data(base64Encoded: b64)!
    }

    private func writeTempPNG(suffix: String = "") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-dup-\(UUID().uuidString)\(suffix).png")
        try minimalPNG().write(to: url)
        return url
    }

    // MARK: - 重複スキャン正常系

    /// 同一内容の 2 ファイルをライブラリに追加してスキャンし、
    /// exact グループが 1 件・メンバーが 2 件であることを確認する。
    @Test func scanDetectsExactDuplicates() async throws {
        let fixture = try TestLibraryFixture(name: "DupScan", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)

        // 同一内容 (minimalPNG) の 2 ファイルを異なるパスに生成
        let urlA = try writeTempPNG(suffix: "-a")
        let urlB = try writeTempPNG(suffix: "-b")
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try await app.test(.router) { client in
            // 両ファイルをライブラリに追加 (POST /books)
            let addBody = try JSONEncoder().encode(AddBooksRequestDTO(paths: [urlA.path, urlB.path]))
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(addBody))
            ) { response in
                #expect(response.status == .ok)
            }

            // POST /duplicates/scan (W トークン)
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/duplicates/scan",
                method: .post,
                headers: [.authorization: "Bearer W"]
            ) { response in
                #expect(response.status == .ok)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let reply = try decoder.decode(DuplicateScanReply.self, from: Data(buffer: response.body))
                #expect(reply.exact.count == 1)
                #expect(reply.exact.first?.members.count == 2)
                #expect(reply.hashedCount >= 2)
            }
        }
    }

    // MARK: - 権限制限

    /// R トークンでスキャン → 403。
    @Test func scanWithReadTokenForbidden() async throws {
        let fixture = try TestLibraryFixture(name: "DupScanForbidden", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/duplicates/scan",
                method: .post,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    // MARK: - 走査は書庫ごとに 1 本（重複と整合性を合わせて）

    private static let scanRoutes = ["duplicates/scan", "integrity/scan"]
    private static let editHeaders: HTTPFields = [.authorization: "Bearer W", .acceptLanguage: "en"]

    private func makeCore(_ libs: [ServedLibrary], _ control: RequestLoadControl) -> LibraryServerCore {
        LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W"),
                          dataSource: StaticLibraryDataSource(libraries: libs), loadControl: control)
    }

    private func scan(_ client: some TestClientProtocol, _ lib: ServedLibrary, _ route: String,
                      headers: HTTPFields = editHeaders) async throws -> TestResponse {
        try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/\(route)", method: .post, headers: headers) { $0 }
    }

    private func expectScanInProgress(_ response: TestResponse, _ route: String) throws {
        #expect(response.status == .conflict, "\(route)")
        let body = try JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
        #expect(body.error.code == "scan_in_progress", "\(route)")
        #expect(body.error.message == "A scan of this library is already running.", "\(route)")
    }

    /// 断った要求は、走っているほうの印を消さない（何度頼んでも断る）。別の書庫は走査できる。
    @Test func scanIsRefusedWhileAnotherIsRunning() async throws {
        let busy = try TestLibraryFixture(name: "ScanBusy", bookCount: 1); defer { busy.cleanup() }
        let other = try TestLibraryFixture(name: "ScanOther", bookCount: 1); defer { other.cleanup() }
        let (busyLib, otherLib) = (busy.servedLibrary(), other.servedLibrary())
        let control = RequestLoadControl()
        #expect(await control.scans.begin(busyLib.uuid))
        try await makeCore([busyLib, otherLib], control).buildApplication().test(.router) { client in
            for route in Self.scanRoutes + Self.scanRoutes {
                try expectScanInProgress(try await scan(client, busyLib, route), route)
            }
            for route in Self.scanRoutes {
                #expect(try await scan(client, otherLib, route).status == .ok, "\(route)")
            }
            await control.scans.end(busyLib.uuid)
            for route in Self.scanRoutes {
                #expect(try await scan(client, busyLib, route).status == .ok, "\(route)")
            }
        }
    }

    /// 権限と書庫は、走査中かどうかより先に確かめる。
    @Test func accessIsCheckedBeforeTheRunningScan() async throws {
        let fixture = try TestLibraryFixture(name: "ScanAccess", bookCount: 1, locked: true, password: "pw")
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let missing = ServedLibrary(uuid: "missing", name: "missing", bundleURL: lib.bundleURL, db: lib.db, isLocked: false)
        let control = RequestLoadControl()
        #expect(await control.scans.begin(lib.uuid))
        #expect(await control.scans.begin(missing.uuid))
        try await makeCore([lib], control).buildApplication().test(.router) { client in
            for route in Self.scanRoutes {
                #expect(try await scan(client, lib, route, headers: [.authorization: "Bearer R"]).status == .forbidden)
                let locked = try await scan(client, lib, route)
                #expect(locked.status == .forbidden, "\(route)")
                #expect(locked.headers[.init("X-Library-Locked")!] == "1", "\(route)")
                #expect(try await scan(client, missing, route).status == .notFound, "\(route)")
            }
        }
    }

    /// 配信中の書庫を `pauseAt` 回目に聞きに来たときだけ止まるデータソース。後から届く通知が聞きに来ても止まらない。
    private struct PausingSource: LibraryServerDataSource {
        let library: ServedLibrary
        let pauseAt: Int
        let calls = LockedValue(0)
        let paused = LockedValue(false)
        let entered = AsyncGate()
        let released = AsyncGate()

        func servedLibraries() async -> [ServedLibrary] {
            var call = 0
            calls.mutate { $0 += 1; call = $0 }
            if call == pauseAt {
                paused.set(true)
                await entered.open()
                await released.wait()
            }
            return [library]
        }
    }

    /// 走っている間は、同じ部品の組を使う別のサーバの走査も断る。終われば次の走査は通る。
    @Test(arguments: scanRoutes)
    func runningScanBlocksOthersUntilItFinishes(running: String) async throws {
        let fixture = try TestLibraryFixture(name: "ScanRunning", bookCount: 1); defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let control = RequestLoadControl()
        // The first look finds the library for the request; the second is made by the scan itself.
        let source = PausingSource(library: lib, pauseAt: 2)
        let first = LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W"),
                                      dataSource: source, loadControl: control)
        let second = makeCore([lib], control)
        try await first.buildApplication().test(.router) { client in
            async let firstStatus = {
                do {
                    let status = try await self.scan(client, lib, running).status
                    await source.entered.open()  // never leave the test waiting if the scan did not pause
                    return status
                } catch {
                    await source.entered.open()
                    throw error
                }
            }()
            await source.entered.wait()
            #expect(source.paused.value, "the scan did not stop halfway")
            let refused: [TestResponse]
            do {
                refused = try await second.buildApplication().test(.router) { other in
                    var responses: [TestResponse] = []
                    for route in Self.scanRoutes { responses.append(try await self.scan(other, lib, route)) }
                    return responses
                }
            } catch {
                await source.released.open()
                throw error
            }
            await source.released.open()
            #expect(try await firstStatus == .ok)
            for (route, response) in zip(Self.scanRoutes, refused) { try expectScanInProgress(response, route) }
            for route in Self.scanRoutes {
                #expect(try await scan(client, lib, route).status == .ok, "\(route)")
            }
        }
    }

    /// 読めないファイルのハッシュに失敗した走査の後も、次の走査は通る。
    @Test func scanCanRunAgainAfterUnreadableFiles() async throws {
        let fixture = try TestLibraryFixture(name: "ScanUnreadable", bookCount: 0); defer { fixture.cleanup() }
        let files = try ["a", "b"].map { name in
            let url = fixture.outsideDirectory.appendingPathComponent("\(name).png")
            try minimalPNG().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            _ = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: name, path: url.path, dateAdded: Date()))
            return url
        }
        let lib = fixture.servedLibrary()
        try await makeCore([lib], RequestLoadControl()).buildApplication().test(.router) { client in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let failed = try await scan(client, lib, "duplicates/scan")
            let reply = try decoder.decode(DuplicateScanReply.self, from: Data(buffer: failed.body))
            #expect(reply.candidateCount == files.count)
            #expect(reply.hashedCount == 0)
            for route in Self.scanRoutes {
                #expect(try await scan(client, lib, route).status == .ok, "\(route)")
            }
        }
    }
}
