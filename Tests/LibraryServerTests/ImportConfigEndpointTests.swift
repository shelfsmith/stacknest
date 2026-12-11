// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// per-library import-config（GET/PUT）＋ global import-config（GET/PUT）。
/// global は UserDefaults.standard を mutate するため `.serialized` で直列化し、
/// 各テストの末尾で元値へ復元する。
@Suite("import-config endpoint", .serialized)
struct ImportConfigEndpointTests {

    private func makeApp(fixture: TestLibraryFixture, adminTier: Bool = false) -> some ApplicationProtocol {
        LibraryServerCore(
            config: fixture.openConfig(adminTier: adminTier),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()])
        ).buildApplication()
    }

    // MARK: - per-library

    /// G72 B19①: 範囲外の thickBookThreshold（200・1）は 5...100 に収めて保存し、PUT の応答も続く GET も
    /// 収めた値で一致する（手本 GeneralSettingsEndpointTests.putClampsGenerationsInResponseAndGet）。
    @Test(arguments: [(200, 100), (1, 5)])
    func perLibraryPutClampsThresholdInResponseAndGet(sent: Int, clamped: Int) async throws {
        let fixture = try TestLibraryFixture(name: "ICLibClamp", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)
        let body = try JSONEncoder().encode(ImportConfigDTO(autoClassifyEnabled: true, thickBookThreshold: sent))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in
                #expect(resp.status == .ok)
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.thickBookThreshold == clamped)
                #expect(dto.autoClassifyEnabled == true)
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .get, headers: [.authorization: "Bearer W"]
            ) { resp in
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.thickBookThreshold == clamped)
            }
        }
    }

    /// 未設定なら autoClassifyEnabled=nil / thickBookThreshold=nil。
    @Test func perLibraryGetDefaultIsNil() async throws {
        let fixture = try TestLibraryFixture(name: "ICLibDefault", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { resp in
                #expect(resp.status == .ok)
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.autoClassifyEnabled == nil)
                #expect(dto.thickBookThreshold == nil)
            }
        }
    }

    /// PUT(false/50) → GET 反映。
    @Test func perLibraryPutThenGetRoundtrip() async throws {
        let fixture = try TestLibraryFixture(name: "ICLibRound", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)
        let body = try JSONEncoder().encode(ImportConfigDTO(autoClassifyEnabled: false, thickBookThreshold: 50))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .ok) }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .get, headers: [.authorization: "Bearer W"]
            ) { resp in
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.autoClassifyEnabled == false)
                #expect(dto.thickBookThreshold == 50)
            }
        }
    }

    /// PUT(nil/nil) で override 削除 → GET が nil に戻る。
    @Test func perLibraryPutNilClearsOverride() async throws {
        let fixture = try TestLibraryFixture(name: "ICLibClear", bookCount: 0)
        defer { fixture.cleanup() }
        // 事前に override を入れておく。
        try fixture.db.setLibrarySetting(key: ImportDefaults.libAutoClassifyKey, value: "false")
        try fixture.db.setLibrarySetting(key: ImportDefaults.libThickThresholdKey, value: "42")
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)
        let body = try JSONEncoder().encode(ImportConfigDTO(autoClassifyEnabled: nil, thickBookThreshold: nil))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .ok) }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .get, headers: [.authorization: "Bearer W"]
            ) { resp in
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.autoClassifyEnabled == nil)
                #expect(dto.thickBookThreshold == nil)
            }
        }
    }

    // MARK: - per-library: preferEPUBTitle（G54-S4 Task 7・autoClassifyEnabled と同じ書き方）

    /// 未設定なら preferEPUBTitle=nil。
    @Test func perLibraryPreferEPUBTitleGetDefaultIsNil() async throws {
        let fixture = try TestLibraryFixture(name: "ICLibPTDefault", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { resp in
                #expect(resp.status == .ok)
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.preferEPUBTitle == nil)
            }
        }
    }

    /// PUT(true) → GET 反映。
    @Test func perLibraryPreferEPUBTitlePutThenGetRoundtrip() async throws {
        let fixture = try TestLibraryFixture(name: "ICLibPTRound", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)
        let body = try JSONEncoder().encode(ImportConfigDTO(preferEPUBTitle: true))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .ok) }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .get, headers: [.authorization: "Bearer W"]
            ) { resp in
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.preferEPUBTitle == true)
            }
        }
    }

    /// PUT(nil) で override 削除 → GET が nil に戻る。
    @Test func perLibraryPreferEPUBTitlePutNilClearsOverride() async throws {
        let fixture = try TestLibraryFixture(name: "ICLibPTClear", bookCount: 0)
        defer { fixture.cleanup() }
        // 事前に override を入れておく。
        try fixture.db.setLibrarySetting(key: ImportDefaults.libPreferEPUBTitleKey, value: "true")
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)
        let body = try JSONEncoder().encode(ImportConfigDTO(preferEPUBTitle: nil))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .ok) }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .get, headers: [.authorization: "Bearer W"]
            ) { resp in
                let dto = try JSONDecoder().decode(ImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.preferEPUBTitle == nil)
            }
        }
    }

    /// PUT は RW 専用：R は 403。
    @Test func perLibraryPutRequiresWrite() async throws {
        let fixture = try TestLibraryFixture(name: "ICLibForbidden", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)
        let body = try JSONEncoder().encode(ImportConfigDTO(autoClassifyEnabled: true, thickBookThreshold: nil))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer R", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .forbidden) }
        }
    }

    /// G12b-3a: per-library PUT は admin 専用 — edit トークンでは 403、admin トークンでは 2xx。
    @Test func putImportConfigRequiresAdmin() async throws {
        let body = try JSONEncoder().encode(ImportConfigDTO(autoClassifyEnabled: true, thickBookThreshold: nil))

        // edit トークン（adminTier: false, Bearer W）→ 403
        let editFixture = try TestLibraryFixture(name: "ICAdminTierEdit", bookCount: 0)
        defer { editFixture.cleanup() }
        let editLib = editFixture.servedLibrary()
        let editApp = makeApp(fixture: editFixture, adminTier: false)
        try await editApp.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(editLib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .forbidden) }
        }

        // admin トークン（adminTier: true, Bearer W）→ 2xx
        let adminFixture = try TestLibraryFixture(name: "ICAdminTierAdmin", bookCount: 0)
        defer { adminFixture.cleanup() }
        let adminLib = adminFixture.servedLibrary()
        let adminApp = makeApp(fixture: adminFixture, adminTier: true)
        try await adminApp.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(adminLib.uuid)/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .ok) }
        }
    }

    // MARK: - global

    /// global PUT(35) → GET で 35。末尾で元値へ復元。
    // Important 2 修正: PUT ボディが `GlobalImportConfigDTO(autoClassifyEnabled:thickBookThreshold:)` の
    // ように preferEPUBTitle を省略すると DTO の既定値 false が使われ、サーバはそれを無条件に
    // グローバル設定へ書き込む（LibraryServerCore.swift の `ImportDefaults.setGlobalPreferEPUBTitle(dto.preferEPUBTitle)`）。
    // この 3 つ目の鍵を保存・復元していなかったため、このテストがユーザーの preferEPUBTitle 設定を
    // 黙って false へ書き換えたまま終わっていた（他テストとの直列化・実行順序次第で影響が残る）。
    @Test func globalPutThenGetRoundtrip() async throws {
        let savedAC = ImportDefaults.globalAutoClassify()
        let savedTH = ImportDefaults.globalThickThreshold()
        let savedPT = ImportDefaults.globalPreferEPUBTitle()
        defer {
            ImportDefaults.setGlobalAutoClassify(savedAC)
            ImportDefaults.setGlobalThickThreshold(savedTH)
            ImportDefaults.setGlobalPreferEPUBTitle(savedPT)
        }
        let fixture = try TestLibraryFixture(name: "ICGlobal", bookCount: 0)
        defer { fixture.cleanup() }
        let app = makeApp(fixture: fixture, adminTier: true)
        let body = try JSONEncoder().encode(
            GlobalImportConfigDTO(autoClassifyEnabled: false, thickBookThreshold: 35, preferEPUBTitle: savedPT))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in
                #expect(resp.status == .ok)
                let dto = try JSONDecoder().decode(GlobalImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.autoClassifyEnabled == false)
                #expect(dto.thickBookThreshold == 35)
            }
            try await client.execute(
                uri: "/api/v1/import-config",
                method: .get, headers: [.authorization: "Bearer W"]
            ) { resp in
                let dto = try JSONDecoder().decode(GlobalImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.autoClassifyEnabled == false)
                #expect(dto.thickBookThreshold == 35)
            }
        }
    }

    /// global PUT(preferEPUBTitle=true) → GET で true。末尾で元値へ復元（G54-S4 Task 7）。
    @Test func globalPreferEPUBTitlePutThenGetRoundtrip() async throws {
        let savedAC = ImportDefaults.globalAutoClassify()
        let savedTH = ImportDefaults.globalThickThreshold()
        let savedPT = ImportDefaults.globalPreferEPUBTitle()
        defer {
            ImportDefaults.setGlobalAutoClassify(savedAC)
            ImportDefaults.setGlobalThickThreshold(savedTH)
            ImportDefaults.setGlobalPreferEPUBTitle(savedPT)
        }
        let fixture = try TestLibraryFixture(name: "ICGlobalPT", bookCount: 0)
        defer { fixture.cleanup() }
        let app = makeApp(fixture: fixture, adminTier: true)
        let body = try JSONEncoder().encode(GlobalImportConfigDTO(autoClassifyEnabled: false, thickBookThreshold: 35, preferEPUBTitle: true))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/import-config",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in
                #expect(resp.status == .ok)
                let dto = try JSONDecoder().decode(GlobalImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.preferEPUBTitle == true)
            }
            try await client.execute(
                uri: "/api/v1/import-config",
                method: .get, headers: [.authorization: "Bearer W"]
            ) { resp in
                let dto = try JSONDecoder().decode(GlobalImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.preferEPUBTitle == true)
            }
        }
    }

    /// global PUT は RW 専用：R は 403。
    @Test func globalPutRequiresWrite() async throws {
        let fixture = try TestLibraryFixture(name: "ICGlobalForbidden", bookCount: 0)
        defer { fixture.cleanup() }
        let app = makeApp(fixture: fixture)
        let body = try JSONEncoder().encode(
            GlobalImportConfigDTO(autoClassifyEnabled: true, thickBookThreshold: 20, preferEPUBTitle: false))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/import-config",
                method: .put,
                headers: [.authorization: "Bearer R", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .forbidden) }
        }
    }

    // MARK: - global PUT と書庫の scope

    /// グラントのモードのサーバ。admin の 2 本（全書庫・1 書庫に限る）を持つ。
    private func makeGrantApp(fixture: TestLibraryFixture) -> some ApplicationProtocol {
        let lib = fixture.servedLibrary()
        let epoch = Date(timeIntervalSince1970: 0)
        let repo = InMemoryGrantRepository(initial: [
            Grant(id: "ic-all", label: "all", token: "IC-ALL", tier: .admin, scope: .all, createdAt: epoch),
            Grant(id: "ic-one", label: "one", token: "IC-ONE", tier: .admin,
                  scope: .libraries([lib.uuid]), createdAt: epoch),
        ])
        return LibraryServerCore(
            config: .init(port: 0, token: "unused", editToken: nil, grantRepository: repo),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
    }

    /// 書庫を限った admin は全体の既定を変えられない（403・値は変わらない）。
    @Test func globalPutRejectsLibraryScopedAdmin() async throws {
        let savedAC = ImportDefaults.globalAutoClassify()
        let savedTH = ImportDefaults.globalThickThreshold()
        let savedPT = ImportDefaults.globalPreferEPUBTitle()
        defer {
            ImportDefaults.setGlobalAutoClassify(savedAC)
            ImportDefaults.setGlobalThickThreshold(savedTH)
            ImportDefaults.setGlobalPreferEPUBTitle(savedPT)
        }
        let fixture = try TestLibraryFixture(name: "ICGlobalScoped", bookCount: 0)
        defer { fixture.cleanup() }
        let app = makeGrantApp(fixture: fixture)
        let sentTH = savedTH == 41 ? 42 : 41
        let body = try JSONEncoder().encode(
            GlobalImportConfigDTO(autoClassifyEnabled: !savedAC, thickBookThreshold: sentTH, preferEPUBTitle: !savedPT))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/import-config", method: .put,
                headers: [.authorization: "Bearer IC-ONE", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in #expect(resp.status == .forbidden) }
            // 読むのは今どおり、書庫を限ったグラントでもできる。
            try await client.execute(
                uri: "/api/v1/import-config", method: .get,
                headers: [.authorization: "Bearer IC-ONE"]
            ) { resp in #expect(resp.status == .ok) }
        }
        #expect(ImportDefaults.globalAutoClassify() == savedAC)
        #expect(ImportDefaults.globalThickThreshold() == savedTH)
        #expect(ImportDefaults.globalPreferEPUBTitle() == savedPT)
    }

    /// 全書庫の admin は今どおり変えられる。
    @Test func globalPutAllowsFullScopeAdmin() async throws {
        let savedAC = ImportDefaults.globalAutoClassify()
        let savedTH = ImportDefaults.globalThickThreshold()
        let savedPT = ImportDefaults.globalPreferEPUBTitle()
        defer {
            ImportDefaults.setGlobalAutoClassify(savedAC)
            ImportDefaults.setGlobalThickThreshold(savedTH)
            ImportDefaults.setGlobalPreferEPUBTitle(savedPT)
        }
        let fixture = try TestLibraryFixture(name: "ICGlobalAll", bookCount: 0)
        defer { fixture.cleanup() }
        let app = makeGrantApp(fixture: fixture)
        let body = try JSONEncoder().encode(
            GlobalImportConfigDTO(autoClassifyEnabled: savedAC, thickBookThreshold: 37, preferEPUBTitle: savedPT))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/import-config", method: .put,
                headers: [.authorization: "Bearer IC-ALL", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in
                #expect(resp.status == .ok)
                let dto = try JSONDecoder().decode(GlobalImportConfigDTO.self, from: Data(buffer: resp.body))
                #expect(dto.thickBookThreshold == 37)
            }
        }
    }

    // MARK: - add 解決（per-library override ?? global）

    /// per-library override を設定した状態で add しても本が追加できる
    /// （add ハンドラが override 読み取り経路を通っても壊れないことの確認）。
    @Test func addUsesPerLibraryOverride() async throws {
        let fixture = try TestLibraryFixture(name: "ICAddOverride", bookCount: 0)
        defer { fixture.cleanup() }
        // autoClassify=false を per-library override として設定。
        try fixture.db.setLibrarySetting(key: ImportDefaults.libAutoClassifyKey, value: "false")
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)
        // 最小 PNG を一時ファイルに書く。
        let b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let pngURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ic-add-\(UUID().uuidString).png")
        try Data(base64Encoded: b64)!.write(to: pngURL)
        defer { try? FileManager.default.removeItem(at: pngURL) }
        try await app.test(.router) { client in
            let body = try JSONEncoder().encode(AddBooksRequestDTO(paths: [pngURL.path]))
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(bytes: Array(body))
            ) { resp in
                #expect(resp.status == .ok)
                let reply = try JSONDecoder().decode(AddBooksReplyDTO.self, from: Data(buffer: resp.body))
                #expect(reply.addedIDs.count == 1)
            }
        }
        // override=false（自動分類 OFF）が実際に解決へ反映されたことを検証:
        // BookImporter は autoClassify OFF 時、ファイルを未分類(bookType=0)で登録する。
        let books = try fixture.db.fetchAllBooks()
        #expect(books.count == 1)
        #expect(books.first?.bookType == 0)
    }

    // MARK: - settings routes and other preferences

    /// HTTP の設定の道（一般設定・全体の取り込み既定・書庫の取り込み設定）は、
    /// ファイルの場所を指定する操作の設定値と足した拡張子の一覧を書き換えない。
    /// 全体の取り込み既定の鍵はこの suite（`.serialized`）だけが書く。未設定だった鍵は消して戻す。
    @Test func httpSettingsRoutesDoNotTouchGateOrUserExtensions() async throws {
        let standard = UserDefaults.standard
        let watchedKeys = [ServerPreferences.allowsRemotePathOperationsKey, UserExtensionStore.defaultsKey]
        func snapshot() -> [String: Data?] {
            var out: [String: Data?] = [:]
            for key in watchedKeys {
                out[key] = standard.object(forKey: key).flatMap {
                    try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0)
                }
            }
            return out
        }
        let before = snapshot()
        let globalKeys = [ImportDefaults.autoClassifyKey, ImportDefaults.thickThresholdKey, ImportDefaults.preferEPUBTitleKey]
        let savedGlobal: [(String, Any?)] = globalKeys.map { ($0, standard.object(forKey: $0)) }
        defer {
            for (key, value) in savedGlobal {
                if let value { standard.set(value, forKey: key) } else { standard.removeObject(forKey: key) }
            }
        }

        let fixture = try TestLibraryFixture(name: "ICSettingsKeys", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture, adminTier: true)
        let headers: HTTPFields = [.authorization: "Bearer W", .contentType: "application/json"]
        let general = try JSONEncoder().encode(
            GeneralSettingsDTO(displayName: "x", backupEnabled: true, backupGenerations: 5))
        let global = try JSONEncoder().encode(
            GlobalImportConfigDTO(autoClassifyEnabled: false, thickBookThreshold: 30, preferEPUBTitle: true))
        let perLibrary = try JSONEncoder().encode(
            ImportConfigDTO(autoClassifyEnabled: true, thickBookThreshold: 20))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/general-settings", method: .put,
                headers: headers, body: .init(bytes: Array(general))
            ) { #expect($0.status == .ok) }
            try await client.execute(
                uri: "/api/v1/import-config", method: .put,
                headers: headers, body: .init(bytes: Array(global))
            ) { #expect($0.status == .ok) }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/import-config", method: .put,
                headers: headers, body: .init(bytes: Array(perLibrary))
            ) { #expect($0.status == .ok) }
        }
        #expect(snapshot() == before)
    }
}
