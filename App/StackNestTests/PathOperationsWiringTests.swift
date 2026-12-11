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

    @Test(.enabled(if: localControlTokenExists, fullModeSkipReason))
    func localControlFullModeAllowsPathOperations() {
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
/// 共有サーバは試験だけの領域から組む。手元の口の全権の形は、本物の UserDefaults に `local_control_token` が
/// 既にあるときだけ試す（無いと `makeConfig(.full)` が鍵を作って保存するため。無ければ飛ばす）。
@Suite("口ごとのクエリの鍵")
@MainActor
struct QueryCredentialWiringTests {
    @Test func sharedServerAcceptsQueryCredential() throws {
        let name = "QueryCredentialWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ServerController.makeConfig(defaults: defaults).acceptsQueryCredential == true)
    }

    @Test(.enabled(if: localControlTokenExists, fullModeSkipReason))
    func localControlFullModeRejectsQueryCredential() {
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

/// 口ごとに受ける authority（`Host`）のつなぎ。手元の口は 3 つの `ホスト:ポート` だけを受け、共有の口は確かめない。
@Suite("口ごとの authority")
@MainActor
struct AllowedAuthoritiesWiringTests {
    private static let expected: Set<String> = ["127.0.0.1:12345", "localhost:12345", "[::1]:12345"]

    @Test func sharedServerDoesNotCheckAuthority() throws {
        let name = "AllowedAuthoritiesWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ServerController.makeConfig(defaults: defaults).allowedAuthorities == nil)
    }

    @Test(.enabled(if: localControlTokenExists, fullModeSkipReason))
    func localControlFullModeAllowsLoopbackAuthorities() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .full, viewerRelay: controller.viewerRelay)
        #expect(config.allowedAuthorities == Self.expected)
    }

    @Test func localControlViewerModeAllowsLoopbackAuthorities() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        #expect(config.allowedAuthorities == Self.expected)
    }
}

/// 「Tailscale からの接続だけ受ける」のつなぎ。共有サーバは設定に従い（要求のたびに読む）、手元の口は確かめない。
@Suite("口ごとの Tailscale だけの受け付け", .serialized)
@MainActor
struct TailscaleOnlyWiringTests {
    @Test func sharedServerFollowsPreference() throws {
        let name = "TailscaleOnlyWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let config = ServerController.makeConfig(defaults: defaults)
        let peers = try #require(config.tailscaleOnlyPeers)

        #expect(peers() == nil)   // 既定は OFF（確かめない）
        ServerPreferences.setAcceptsOnlyTailscalePeers(true, defaults: defaults)
        // 同じ config のまま ON になる。この Mac に Tailscale が無ければ空の配列（loopback だけが通る）。
        let current = try #require(peers())
        #expect(current.allSatisfy { TailscaleAddress.contains($0) })
        ServerPreferences.setAcceptsOnlyTailscalePeers(false, defaults: defaults)
        #expect(peers() == nil)
    }

    @Test(.enabled(if: localControlTokenExists, fullModeSkipReason))
    func localControlFullModeDoesNotCheckPeers() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .full, viewerRelay: controller.viewerRelay)
        #expect(config.tailscaleOnlyPeers == nil)
    }

    @Test func localControlViewerModeDoesNotCheckPeers() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        #expect(config.tailscaleOnlyPeers == nil)
    }
}

/// 試験のホストは作者のアプリと UserDefaults を共有する。`LocalControlController.makeConfig(mode: .full)` は
/// `ServerPreferences.localControlToken()` を呼び、鍵が無ければ作って保存するので、鍵が既にあるときだけ呼ぶ。
/// キーの名前は `ServerPreferences` の非公開の定数と同じ（ここでは読むだけ）。
let localControlTokenExists: Bool = {
    guard let t = UserDefaults.standard.string(forKey: "local_control_token") else { return false }
    return !t.isEmpty
}()
let fullModeSkipReason: Comment =
    "local_control_token が UserDefaults.standard に無い（makeConfig(.full) が鍵を作って保存するので呼ばない）"

/// リモートの 403 に理由（code と文）が付いていれば、その文を出す。
@Suite("理由の付いた 403 の表示")
@MainActor
struct ForbiddenWithReasonMessageTests {
    @Test func coded403ShowsServerMessage() {
        let e = RemoteClientError.forbiddenWithReason(code: "path_operations_disabled", message: "Not allowed here")
        #expect(RemoteLibraryState.message(for: e) == "Not allowed here")
    }
}
