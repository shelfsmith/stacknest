// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryStore
import LibraryServer
@testable import StackNest

/// G72 B19②: 手元の口（ローカルコントロール。CLI／MCP が使う）にも、共有サーバと同じ
/// 「監視フォルダを今すぐスキャン」の受け口をつなぐ。受け口が無いと scan-now・import-existing は 501 になる。
/// `.serialized`: `AppState.activeInstances` はプロセスで共有する。
@Suite("G72: 手元の口の今すぐスキャン", .serialized)
@MainActor
struct LocalControlScanNowTests {

    /// 開いた状態の AppState（DB はメモリ上）。呼び出し側が closeBundle で片付ける。
    private func openState() throws -> AppState {
        let state = AppState(bundleURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("g72-scan-\(UUID().uuidString).stacknest"))
        let db = try Database.openInMemory()
        try db.migrate()
        try state.finishOpening(db: db)
        state.librarySettings?.backupEnabled = false   // closeBundle でバックアップを作らない
        return state
    }

    /// 手元の口の設定は受け口を持つ（持たないと scan-now が 501 になり、import-existing も止まる）。
    @Test func localControlConfigHasScanNowHandler() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 0, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        #expect(config.onScanNowRequested != nil)
    }

    /// その書庫を開いている AppState だけでスキャンが走る。
    @Test func scanWatchedFoldersScansOnlyTheMatchingLibrary() throws {
        let target = try openState()
        defer { target.closeBundle() }
        let other = try openState()
        defer { other.closeBundle() }
        let uuid = try #require(target.librarySettings?.libraryUUID)

        LocalControlController.scanWatchedFolders(libraryUUID: uuid)

        #expect(target.scanWatchedFoldersNowCallCountForTesting == 1)
        #expect(other.scanWatchedFoldersNowCallCountForTesting == 0)
    }

    /// 設定の受け口を呼ぶと（サーバの道が呼ぶのと同じ）、その書庫のスキャンが走る。
    @Test func configHandlerReachesTheOpenLibrary() async throws {
        let state = try openState()
        defer { state.closeBundle() }
        let uuid = try #require(state.librarySettings?.libraryUUID)
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 0, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        let handler = try #require(config.onScanNowRequested)

        handler(uuid)

        try await waitUntil("scan requested on the open library") {
            state.scanWatchedFoldersNowCallCountForTesting == 1
        }
    }
}
