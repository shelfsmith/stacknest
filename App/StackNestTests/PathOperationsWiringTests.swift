// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryServer
import RemoteClient
@testable import StackNest

/// ファイルの場所を指定する操作（本の追加・再リンク・監視フォルダの追加と変更）を、口ごとに許すかのつなぎ。
/// 共有サーバは設定のスイッチに従い（要求のたびに読む＝再起動なし）、手元の口は全権の形だけが許す。
@Suite("口ごとのファイルの場所を指定する操作", .serialized)
@MainActor
struct PathOperationsWiringTests {

    /// 試験だけの UserDefaults（本物の設定に触らない）。
    private func scratchDefaults() throws -> (UserDefaults, String) {
        let name = "PathOperationsWiringTests-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: name)), name)
    }

    @Test func sharedServerConfigFollowsPreference() throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let config = ServerController.makeConfig(defaults: defaults)

        #expect(config.allowsPathOperations() == false)   // 既定は閉じる
        ServerPreferences.setAllowsRemotePathOperations(true, defaults: defaults)
        #expect(config.allowsPathOperations() == true)    // 同じ config のまま開く（再起動なし）
        ServerPreferences.setAllowsRemotePathOperations(false, defaults: defaults)
        #expect(config.allowsPathOperations() == false)
    }

    @Test func localControlFullModeAllowsPathOperations() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 0, mode: .full, viewerRelay: controller.viewerRelay)
        #expect(config.allowsPathOperations() == true)
    }

    @Test func localControlViewerModeDisallows() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 0, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        #expect(config.allowsPathOperations() == false)
    }
}

/// クエリの鍵（`?token=`）を受けるかの口ごとのつなぎ。共有サーバは受け（イベントの購読のため）、手元の口は受けない。
/// 本物の UserDefaults には書かない（共有サーバは試験だけの領域から組み、手元の口は作った config を読むだけ）。
@Suite("口ごとのクエリの鍵")
@MainActor
struct QueryCredentialWiringTests {
    @Test func sharedServerAcceptsQueryCredential() throws {
        let name = "QueryCredentialWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ServerController.makeConfig(defaults: defaults).acceptsQueryCredential == true)
    }

    @Test func localControlFullModeRejectsQueryCredential() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .full, viewerRelay: controller.viewerRelay)
        #expect(config.acceptsQueryCredential == false)
    }

    @Test func localControlViewerModeRejectsQueryCredential() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        #expect(config.acceptsQueryCredential == false)
    }
}

/// リモートの 403 に理由（code と文）が付いていれば、その文を出す。
@Suite("理由の付いた 403 の表示")
@MainActor
struct ForbiddenWithReasonMessageTests {
    @Test func coded403ShowsServerMessage() {
        let e = RemoteClientError.forbiddenWithReason(code: "path_operations_disabled", message: "Not allowed here")
        #expect(RemoteLibraryState.message(for: e) == "Not allowed here")
    }
}
