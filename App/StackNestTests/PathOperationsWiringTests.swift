// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryServer
import LibraryServerAPI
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
        // 同じ config のまま ON になる。既定ではこの Mac の Tailscale のアドレスを読む（無ければ空の配列で、loopback だけが通る）。
        let current = try #require(peers())
        let expected = NetworkInterfaces.tailscaleAddresses()
        #expect(current.map(\.ip) == expected.map(\.ip))
        #expect(current.map(\.interface) == expected.map(\.interface))
        ServerPreferences.setAcceptsOnlyTailscalePeers(false, defaults: defaults)
        #expect(peers() == nil)
    }

    @Test func sharedServerPassesEachAddressWithItsInterface() throws {
        let name = "TailscaleOnlyWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let addresses = [
            NetworkInterfaces.Address(interface: "utun4", ip: "100.64.0.10", family: .ipv4),
            NetworkInterfaces.Address(interface: "utun4", ip: "fd7a:115c:a1e0::10", family: .ipv6),
            NetworkInterfaces.Address(interface: "utun7", ip: "100.64.0.11", family: .ipv4),
        ]
        let config = ServerController.makeConfig(defaults: defaults, tailscaleAddresses: { addresses })
        let peers = try #require(config.tailscaleOnlyPeers)

        #expect(peers() == nil)
        ServerPreferences.setAcceptsOnlyTailscalePeers(true, defaults: defaults)
        // 並びを保ち、アドレスごとにそれを持つインターフェースを組にして渡す。
        #expect(peers() == [
            TailscaleLocalAddress(ip: "100.64.0.10", interface: "utun4"),
            TailscaleLocalAddress(ip: "fd7a:115c:a1e0::10", interface: "utun4"),
            TailscaleLocalAddress(ip: "100.64.0.11", interface: "utun7"),
        ])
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

/// 共有の口の Host の名前のつなぎ。共有サーバはこの Mac の名前を渡し、手元の口は渡さない（今の authority の判定だけ）。
@Suite("口ごとの Host の名前")
@MainActor
struct SharedHostNamesWiringTests {
    @Test func sharedServerPassesThisMacsNames() throws {
        let name = "SharedHostNamesWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        // 既定では、アプリ全体で 1 つの `LocalHostNames` が覚えている名前を渡す。
        let names = try #require(ServerController.makeConfig(defaults: defaults).sharedHostNames)
        #expect(names() == LocalHostNames.shared.current)
    }

    @Test func sharedServerPassesTheGivenNames() throws {
        let name = "SharedHostNamesWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let hostNames = LocalHostNames(hostName: { "Studio-Mac.local" }, localHostName: { "Studio-Mac" },
                                       tailscaleAddresses: { [] }, reverseLookup: { _ in .noName })
        let names = try #require(ServerController.makeConfig(defaults: defaults, hostNames: hostNames).sharedHostNames)
        #expect(names() == ["studio-mac.local", "studio-mac"])
    }

    @Test(.enabled(if: localControlTokenExists, fullModeSkipReason))
    func localControlFullModeDoesNotPassNames() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .full, viewerRelay: controller.viewerRelay)
        #expect(config.sharedHostNames == nil)
    }

    @Test func localControlViewerModeDoesNotPassNames() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        #expect(config.sharedHostNames == nil)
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

/// 施錠した書庫の数を出さないかのつなぎ。共有サーバは出さず、手元の口は出す。
@Suite("口ごとの施錠した書庫の数")
@MainActor
struct LockedLibraryCountsWiringTests {
    @Test func sharedServerHidesLockedLibraryCounts() throws {
        let name = "LockedLibraryCountsWiringTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ServerController.makeConfig(defaults: defaults).hidesLockedLibraryCounts == true)
    }

    @Test(.enabled(if: localControlTokenExists, fullModeSkipReason))
    func localControlFullModeShowsLockedLibraryCounts() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .full, viewerRelay: controller.viewerRelay)
        #expect(config.hidesLockedLibraryCounts == false)
    }

    @Test func localControlViewerModeShowsLockedLibraryCounts() {
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: .viewerTokensOnly,
                                                       viewerRelay: controller.viewerRelay)
        #expect(config.hidesLockedLibraryCounts == false)
    }
}

/// リモートの保守の `maintenance/status` と起動の POST だけに答える URLProtocol。
/// 記録は URLSession のスレッドと main の両方から触るので `NSLock` で包む。
final class RemoteMaintenanceStatusStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedStatusHits = 0
    static var statusHits: Int {
        get { lock.withLock { storedStatusHits } }
        set { lock.withLock { storedStatusHits = newValue } }
    }
    /// `GET /libraries` に返す書庫（nil なら 500）と、その取得の回数。
    nonisolated(unsafe) private static var storedListed: LibraryDTO?
    nonisolated(unsafe) private static var storedLibrariesHits = 0
    static var listed: LibraryDTO? {
        get { lock.withLock { storedListed } }
        set { lock.withLock { storedListed = newValue } }
    }
    static var librariesHits: Int {
        get { lock.withLock { storedLibrariesHits } }
        set { lock.withLock { storedLibrariesHits = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        var status = 404
        var body = Data("{}".utf8)
        if url.path.hasSuffix("/maintenance/status") {
            Self.lock.withLock { Self.storedStatusHits += 1 }
            status = 200
            body = try! JSONEncoder().encode(
                MaintenanceStatusReply(running: true, job: "complete-metadata", done: 3, total: 10, startedAt: 1))
        } else if url.path.hasSuffix("/maintenance/complete-metadata") {
            status = 202
        } else if url.path.hasSuffix("/api/v1/libraries") {
            Self.lock.withLock { Self.storedLibrariesHits += 1 }
            if let listed = Self.listed {
                status = 200
                body = try! JSONEncoder().encode([listed])
            } else {
                status = 500
            }
        }
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// リモートの保守の表示。施錠した書庫ではイベントの数が 0 なので、進み具合は `maintenance/status` から取り、
/// 完了は件数なしの文にする。施錠していない書庫はイベントの数をそのまま使う。
@Suite("リモートの施錠した書庫の保守の表示", .serialized)
@MainActor
final class RemoteLockedMaintenanceTests {
    /// 表示の設定・ブラウズ状態は使い捨ての領域に書く（アプリの設定の領域に残さない）。試験ごとに作り、終わったら消す。
    private let prefsSuiteName = "RemoteLockedMaintenanceTests-\(UUID().uuidString)"

    deinit { UserDefaults().removePersistentDomain(forName: prefsSuiteName) }

    private func makeState(locked: Bool) -> RemoteLibraryState {
        RemoteMaintenanceStatusStub.statusHits = 0
        RemoteMaintenanceStatusStub.librariesHits = 0
        RemoteMaintenanceStatusStub.listed = nil
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RemoteMaintenanceStatusStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let defaults = UserDefaults(suiteName: prefsSuiteName)!
        let s = RemoteLibraryState(
            client: client, serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)",
            libraryName: "テスト", locked: locked, libraryToken: locked ? "lt" : nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: RemoteBrowsePreferences(defaults: defaults))
        s.tier = .admin
        return s
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func lockedLibraryTakesProgressFromStatus() async {
        let s = makeState(locked: true)
        await s.runCompleteMetadata()
        s.handleLiveEvent(.maintenanceProgress(library: s.libraryUUID, job: "complete-metadata", done: 0, total: 0))
        await waitFor { s.maintenanceJob?.total == 10 }
        #expect(s.maintenanceJob == MaintenanceUIState(job: "complete-metadata", done: 3, total: 10))
        #expect(RemoteMaintenanceStatusStub.statusHits >= 1)

        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "done", count: 0))
        #expect(s.maintenanceJob == nil)
        #expect(s.maintenanceResult == String(localized: "メンテナンスが終わりました"))
    }

    @Test func lockedLibraryCancelledLineHasNoCount() async {
        let s = makeState(locked: true)
        await s.runCompleteMetadata()
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "cancelled", count: 0))
        #expect(s.maintenanceResult == String(localized: "中断しました"))
    }

    @Test func unlockedLibraryUsesEventNumbers() async {
        let s = makeState(locked: false)
        await s.runCompleteMetadata()
        s.handleLiveEvent(.maintenanceProgress(library: s.libraryUUID, job: "complete-metadata", done: 2, total: 5))
        #expect(s.maintenanceJob == MaintenanceUIState(job: "complete-metadata", done: 2, total: 5))
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "done", count: 5))
        #expect(s.maintenanceResult == String(localized: "\(5) 件を更新しました"))
        #expect(RemoteMaintenanceStatusStub.statusHits == 0)
    }

    @Test func libraryLockedElsewhereUsesStatusAndCountlessLine() async {
        // 窓を開いたときは施錠していない書庫（書庫の鍵なし）。別の場所で施錠され、要求が施錠の 403 で断られた。
        let s = makeState(locked: false)
        await s.runCompleteMetadata()
        s.presentRemoteError(.libraryLocked)
        // 進み具合はイベントの数ではなく maintenance/status から取る。
        s.handleLiveEvent(.maintenanceProgress(library: s.libraryUUID, job: "complete-metadata", done: 0, total: 0))
        await waitFor { s.maintenanceJob?.total == 10 }
        #expect(RemoteMaintenanceStatusStub.statusHits >= 1)
        #expect(s.maintenanceJob == MaintenanceUIState(job: "complete-metadata", done: 3, total: 10))
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "done", count: 0))
        #expect(s.maintenanceResult == String(localized: "メンテナンスが終わりました"))
    }

    /// 書庫の一覧の取得が 1 回終わるまで待つ。
    private func waitForLockRefresh(_ s: RemoteLibraryState, hits: Int = 1) async {
        await waitFor { RemoteMaintenanceStatusStub.librariesHits >= hits && !s.isLockStateRefreshInFlight }
    }

    /// 別の場所で施錠が解かれたら、設定の変化のイベントで書庫の一覧から読み直し、完了の文に件数を出す。
    @Test func settingsChangeClearsLockWhenServerReportsUnlocked() async {
        let s = makeState(locked: true)
        RemoteMaintenanceStatusStub.listed = LibraryDTO(id: s.libraryUUID, name: "テスト", locked: false, bookCount: 3)
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitForLockRefresh(s)
        await s.runCompleteMetadata()
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "done", count: 4))
        #expect(s.maintenanceResult == String(localized: "\(4) 件を更新しました"))
    }

    /// 別の場所で施錠されたら、設定の変化のイベントで読み直し、完了の文から件数を外す。
    @Test func settingsChangeSetsLockWhenServerReportsLocked() async {
        let s = makeState(locked: false)
        RemoteMaintenanceStatusStub.listed = LibraryDTO(id: s.libraryUUID, name: "テスト", locked: true, bookCount: 0)
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitForLockRefresh(s)
        await s.runCompleteMetadata()
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "done", count: 0))
        #expect(s.maintenanceResult == String(localized: "メンテナンスが終わりました"))
    }

    /// つなぎ直したときも書庫の一覧から読み直す。
    @Test func reconnectRefreshesLockState() async {
        let s = makeState(locked: true)
        RemoteMaintenanceStatusStub.listed = LibraryDTO(id: s.libraryUUID, name: "テスト", locked: false, bookCount: 3)
        s.handleLiveEvent(.connected)
        await waitForLockRefresh(s)
        await s.runCompleteMetadata()
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "done", count: 2))
        #expect(s.maintenanceResult == String(localized: "\(2) 件を更新しました"))
    }

    /// 続けて届いた設定の変化は、取得中の 1 本と、その後の取り直し 1 本にまとめる。
    @Test func repeatedSettingsChangesShareOneRefresh() async {
        let s = makeState(locked: true)
        RemoteMaintenanceStatusStub.listed = LibraryDTO(id: s.libraryUUID, name: "テスト", locked: false, bookCount: 3)
        for _ in 0..<5 { s.handleLiveEvent(.settingsChanged(library: s.libraryUUID)) }
        await waitForLockRefresh(s)
        // Let any stray refresh tasks run before counting.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!s.isLockStateRefreshInFlight)
        #expect(RemoteMaintenanceStatusStub.librariesHits <= 2)
        #expect(RemoteMaintenanceStatusStub.librariesHits >= 1)
    }

    /// 一覧が取れなければ、施錠の状態は変えない。
    @Test func failedRefreshKeepsLockState() async {
        let s = makeState(locked: true)
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitForLockRefresh(s)
        await s.runCompleteMetadata()
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "done", count: 0))
        #expect(s.maintenanceResult == String(localized: "メンテナンスが終わりました"))
    }
}
