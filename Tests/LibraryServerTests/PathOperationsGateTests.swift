// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
@testable import LibraryServer

/// 口ごとの「ファイルの場所を指定する操作」の旗（`LibraryServerConfig.allowsPathOperations`）と、
/// それを `/me` で知らせる `pathOperationsAllowed`。
/// `UserDefaults.standard` を読むので `.serialized` で直列化する。
@Suite("Path operations switch", .serialized)
struct PathOperationsGateTests {

    private func decodeMe(_ buffer: ByteBuffer) throws -> MeReply {
        try JSONDecoder().decode(MeReply.self, from: Data(buffer: buffer))
    }

    /// 既定の config では `/me` が「許されていない」と返す。
    @Test func defaultConfigReportsPathOperationsClosed() async throws {
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [])
        ).buildApplication()
        try await app.test(.router) { client in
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
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", allowsPathOperations: { true }),
            dataSource: StaticLibraryDataSource(libraries: [])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let me = try decodeMe(response.body)
                #expect(me.pathOperationsAllowed == true)
            }
        }
    }

    /// 403 の形: code `path_operations_disabled` と文が `{"error":{"message","code"}}` で返る。
    @Test func pathOperationsDisabledHasCodedShape() throws {
        let error = LibraryServerCore.pathOperationsDisabled()
        #expect(error.status == .forbidden)
        #expect(error.code == "path_operations_disabled")
        #expect(!error.message.isEmpty)
    }

    /// HTTP の設定の道（一般設定・全体の取り込み既定・書庫の取り込み設定）は、
    /// 旗の設定値と足した拡張子の一覧を書き換えない。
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
        let globalBefore = GlobalImportConfigDTO(
            autoClassifyEnabled: ImportDefaults.globalAutoClassify(),
            thickBookThreshold: ImportDefaults.globalThickThreshold(),
            preferEPUBTitle: ImportDefaults.globalPreferEPUBTitle())
        defer {
            ImportDefaults.setGlobalAutoClassify(globalBefore.autoClassifyEnabled)
            ImportDefaults.setGlobalThickThreshold(globalBefore.thickBookThreshold)
            ImportDefaults.setGlobalPreferEPUBTitle(globalBefore.preferEPUBTitle)
        }

        let fixture = try TestLibraryFixture(name: "PathOpsSettings", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: true),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        let headers: HTTPFields = [.authorization: "Bearer W", .contentType: "application/json"]
        let general = try JSONEncoder().encode(
            GeneralSettingsDTO(displayName: "x", backupEnabled: true, backupGenerations: 5))
        // 全体の既定は今の値をそのまま送る（他の試験と同じ値を保つ）。
        let global = try JSONEncoder().encode(globalBefore)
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
