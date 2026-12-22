// SPDX-License-Identifier: MIT
import Foundation
import SwiftUI
import LibraryServer
import LibraryServerAPI
import AppCore

/// アプリ内蔵サーバのライフサイクル管理（設定「共有」タブから操作）。
/// 配信対象 = 開いている ∧ remoteSharingEnabled なライブラリ（AppStateLibraryDataSource）。
@Observable
@MainActor
final class ServerController {
    static let shared = ServerController()

    private(set) var isRunning = false
    private(set) var lastError: String?
    /// 直近の起動エラー分類（UI がダイアログ判定に使う）。成功/停止で nil。
    private(set) var startError: ServerStartError?
    private var serverTask: Task<Void, Never>?
    private var runningCore: LibraryServerCore?   // start で代入・stop で nil

    /// ライフサイクル世代カウンタ。stop() / restart() のたびにインクリメントする。
    /// restart() は await 中に手動 stop（共有トグル OFF）や別 restart が割り込むと、
    /// resume 後の start() が「OFF にしたのに復活」を引き起こすため、開始時の世代を記録し、
    /// await 後に最新世代と一致するときだけ start() する。
    private var lifecycleGeneration = 0

    var port: Int { ServerPreferences.port() }
    // C-③b-2: R/RW トークンの UI・専用メソッドを退役し共有トークンに一本化したため、
    // 旧 `token`/`editToken` 公開プロパティは撤去（config への注入は ServerPreferences を直接参照）。

    /// Codex 事前レビュー Blocker2: 共有ネットワークサーバが `LibraryServerCore` へ注入する
    /// メンテナンスジョブ registry。`LocalControlController.maintenanceRegistry` と同じ
    /// `SharedMaintenanceRegistry.shared` を指すことで、ローカル制御と共有サーバの busy 判定を
    /// 単一の場所に統一する（詳細は `SharedMaintenanceRegistry` のコメント参照）。
    ///
    /// 元々は `start()` 内の `LibraryServerCore(...)` 呼び出しに直書きしていた式をここへ
    /// 名前付きプロパティとして引き上げた ―― 実サーバを起動しない（＝ App test target に
    /// `HummingbirdTesting` を追加しない）テストからも、この配線が壊れていないこと
    /// （`ServerController`/`LocalControlController` が本当に同一インスタンスを注入しているか）
    /// を直接検証できるようにするため（`App/StackNestTests/SharedMaintenanceRegistryTests.swift`）。
    var maintenanceRegistry: MaintenanceJobRegistry { SharedMaintenanceRegistry.shared }

    /// 外部レビュー Low 是正: `maintenanceRegistry` と同じ理由で名前付きプロパティとして
    /// 引き上げる ―― `start()` 内の `LibraryServerCore(...)` 呼び出しがこれを参照することで、
    /// 実サーバを起動しないテストからも「fanout が本当に注入されているか」を検証できる。
    var maintenanceEventFanout: MaintenanceEventFanout { SharedMaintenanceRegistry.fanout }

    /// 重い要求の順番待ち。もう一方の口と同じものを注入する（`SharedRequestLoad` を参照）。
    var loadControl: RequestLoadControl { SharedRequestLoad.shared }

    /// 共有サーバの core を組む（口は開かない。試験は共有するもののつなぎを確かめる）。
    func makeCore(config: LibraryServerConfig) -> LibraryServerCore {
        // Codex 事前レビュー Blocker2: `maintenanceRegistry` を明示的に注入しないと
        // `LibraryServerCore` が自前で別インスタンスを作ってしまい、`LocalControlController`
        // （CLI/MCP・GUI 整合性チェックウィンドウ）と busy 判定が割れる ―― 同じライブラリに
        // 対して共有サーバ経由とローカル経由の 2 本のフルスキャンが並走できてしまい、
        // 一方が確定させた `damaged` を他方の遅れた `ok` が上書きしうる（詳細は
        // `SharedMaintenanceRegistry` のコメント参照）。
        // Codex 2nd review Fix3: `maintenanceEventFanout` も併せて注入する ―― これが無いと
        // このコア（ネットワーク共有。`/events` は他機の `RemoteLibraryState` が実際に購読する）
        // の eventHub へ進捗/完了 SSE が一切配信されない回帰になる。
        // G62: データソースは ServedLibraryPublisher.directory（プロセスで 1 つ）を読むだけ。
        LibraryServerCore(config: config, dataSource: AppStateLibraryDataSource(),
                          maintenanceRegistry: maintenanceRegistry,
                          maintenanceEventFanout: maintenanceEventFanout,
                          loadControl: loadControl)
    }

    func start() {
        guard !isRunning else { return }
        lastError = nil
        startError = nil
        // B2: 既存 token/editToken を既定グラント(read/all, edit/all)へ移行（冪等）。
        GrantStore.migrateIfNeeded(readToken: ServerPreferences.token(),
                                   editToken: ServerPreferences.editToken(), now: Date())
        // B2b: ヘッドレス起動の最初の admin を env から投入（GUI はローカルコントロール=admin で足りる）。
        if let adminToken = ProcessInfo.processInfo.environment["STACKNEST_ADMIN_TOKEN"], !adminToken.isEmpty {
            // 固定 ID（label 変更で重複生成しない）。
            let existing = GrantStore.list().first { $0.id == "env-admin" }
            let g = Grant(id: "env-admin", label: existing?.label ?? "(env) admin", token: adminToken,
                          tier: .admin, scope: .all, createdAt: existing?.createdAt ?? Date())
            GrantStore.upsert(g)
        }
        // この Mac の名前（共有の口が受ける Host）の引き直しを始める。止めるのは `stop()`。
        LocalHostNames.shared.startUpdating()
        let config = Self.makeConfig()
        let core = makeCore(config: config)
        self.runningCore = core
        let app = core.buildApplication()
        isRunning = true
        let portUsed = ServerPreferences.port()
        let generation = lifecycleGeneration
        serverTask = Task {
            do {
                // runService() は ServiceLifecycle 配下で動き、Task.cancel() に応答して
                // graceful shutdown する。ポート使用中などの起動失敗もここで throw される。
                try await app.runService()
            } catch {
                // stop() / restart() による cancel 由来の shutdown も runService() の throw
                // （ServiceGroupError）として現れる。これは正常停止なので、起動失敗（ポート使用中
                // など、cancel を伴わない throw）とだけ区別してエラーを表面化する。
                // cancel 時に classify すると「操作を完了できませんでした(ServiceGroupError)」が
                // lastError に乗り、停止のたびに誤エラー表示されていた（4.2c-10/11 smoke A5）。
                if !Task.isCancelled {
                    await MainActor.run {
                        let classified = ServerStartError.classify(error, port: portUsed)
                        self.startError = classified
                        self.lastError = classified.message
                        // 起動に失敗したら、この Mac の名前の引き直しも止める。その後に stop・restart で
                        // 世代が進んでいれば、新しい起動の引き直しなので止めない。
                        if generation == self.lifecycleGeneration {
                            LocalHostNames.shared.stopUpdating()
                        }
                    }
                }
            }
            // stop・restart の後に新しい起動があれば、その状態をこの古いタスクが書き換えない。
            await MainActor.run {
                if generation == self.lifecycleGeneration {
                    self.isRunning = false
                }
            }
        }
    }

    /// 共有サーバの `LibraryServerConfig` を組む（`start()` が使う。試験は設定のつなぎを確かめる）。
    /// - Parameters:
    ///   - defaults: ポート・トークン・スイッチを読む先（試験は使い捨ての suite を渡す）。
    ///   - tailscaleAddresses: この Mac の Tailscale のアドレスを読む関数（試験は決まった一覧を渡す）。
    ///   - hostNames: この Mac の名前を覚えているもの（試験は差し替えた取得の関数で作ったものを渡す）。
    static func makeConfig(
        defaults: UserDefaults = .standard,
        tailscaleAddresses: @escaping @Sendable () -> [NetworkInterfaces.Address] = { NetworkInterfaces.tailscaleAddresses() },
        hostNames: LocalHostNames = .shared
    ) -> LibraryServerConfig {
        // UserDefaults は読み書きがスレッド安全（Apple の文書）だが、SDK では Sendable でないため明示して渡す。
        nonisolated(unsafe) let switchDefaults = defaults
        return LibraryServerConfig(
            host: "::",                      // dual-stack（IPv4/IPv6 両対応）
            port: ServerPreferences.port(defaults: defaults),
            token: ServerPreferences.token(defaults: defaults),
            editToken: ServerPreferences.editToken(defaults: defaults),
            transcoder: ImageIOTranscoder(),
            defaultPageDirection: ViewerSettings.shared.pageDirection,   // サーバ起動時スナップショット（4.1c）
            onBookChanged: { uuid, bookID in
                // G62（spec §6.3）: 通知ごとに MainActor の Task を作らず、まとめて反映する（橋渡しは無い＝今どおり）。
                ExternalChangeCoalescer.shared.note(book: bookID, in: uuid, origin: .sharedServer)
            },
            onLibrarySettingsChanged: { uuid in
                // 4.2c-6a (C1'): リモートがスタンプ定義を PUT したら、同バンドルを開いている
                // ローカル AppState のインメモリ設定を DB から再読込してライブ反映する。
                // 4.2c-8: ラベルカスタマイズ（custom_field_labels / custom_book_type_labels）の
                // リモート PUT もここでローカルへ即反映する。
                Task { @MainActor in
                    for state in AppState.activeInstances.allObjects
                    where state.librarySettings?.libraryUUID == uuid {
                        state.librarySettings?.reloadStampDefinitions()
                        state.librarySettings?.reloadCustomLabels()
                        // G12b-2c A2: リモートの watch-config PUT を DB から再読込し、ホストの
                        // FolderWatcher をライブ再構成する（追加した監視フォルダを即スキャン開始）。
                        state.librarySettings?.reloadWatchedFolders()
                        state.reloadFolderWatcher()
                        // G12b-3a: リモートの general-settings PUT（displayName/backup_*）を
                        // DB から再読込してホストのローカル UI・配信名へライブ反映する。
                        state.librarySettings?.reloadGeneralSettings()
                        // G24: ロック設定（POST/DELETE /libraries/:lib/lock）も反映する。
                        // これが無いと施錠しても servedLibraries() が isLocked: false を返し続け、
                        // 施錠したつもりの庫が配信上は無施錠のままになる。
                        state.librarySettings?.reloadLockSettings()
                    }
                }
            },
            // G12a: ネットワーク共有の admin も「ファイルをゴミ箱に移動」できるよう trashFile を注入
            // （LocalControlController と同一。サーバ側 tier ゲート requireAdmin() が権限を保証）。
            // G16 A3: resultingItemURL を返す（サーバー側 trashTracker が記録し、restore が
            // それだけを使ってファイルを元へ戻す。クライアント供給パスは使わない＝セキュリティ修正）。
            trashFile: { url in
                var out: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &out)
                return out as URL?
            },
            onLibraryStructureChanged: { uuid in
                // 4.2d-2: リモート RW での add/delete（行集合の変化）を該当ライブラリへ全リロード反映。
                // G62（spec §6.3）: まとめて反映する。
                ExternalChangeCoalescer.shared.noteStructure(in: uuid, origin: .sharedServer)
            },
            grantsProvider: { GrantStore.list() },  // C-③a: 毎リクエスト現在のグラントを参照（ライブ反映/即時失効）
            onScanNowRequested: { uuid in
                // G12b-3a: リモートの「今すぐスキャン」を、該当ライブラリを開いているローカル
                // AppState の FolderWatcher で即時発火する（G72: 手元の口と同じ関数）。
                Task { @MainActor in LocalControlController.scanWatchedFolders(libraryUUID: uuid) }
            },
            sweepRuntimeTempOnStartup: true,  // G21 #6-2: 実サーバ起動経路のみ古い temp を掃除
            // G60: リモートの本の参照ファイル用に本専用トークンを発行・照合する（`POST …/viewer-token`）。
            viewerTokens: ViewerTokenStore.shared,
            viewerTokenIssuer: .sharedServer,
            // ファイルの場所を指定する操作（本の追加・再リンク・監視フォルダの追加と変更）は設定のスイッチに従う。
            // 要求のたびに読むので、スイッチはサーバの再起動なしに効く。
            allowsPathOperations: { ServerPreferences.allowsRemotePathOperations(defaults: switchDefaults) },
            // 「Tailscale からの接続だけ受ける」。要求のたびに設定とこの Mac の Tailscale のアドレスを読むので、
            // スイッチの切り替えも、アプリより後に Tailscale がつながったときも、再起動なしに効く。
            // アドレスとそれを持つインターフェースの組を渡す（門は相手へ返す経路のインターフェースと比べる）。
            tailscaleOnlyPeers: {
                guard ServerPreferences.acceptsOnlyTailscalePeers(defaults: switchDefaults) else { return nil }
                return tailscaleAddresses().map {
                    TailscaleLocalAddress(ip: $0.ip, interface: $0.interface)
                }
            },
            // 共有の口は、IP アドレス・localhost・この Mac の名前の Host だけに答える。名前は
            // `LocalHostNames` が裏で引き直して覚えたものを要求のたびに読む（要求の道では名前を引かない）。
            sharedHostNames: { hostNames.current },
            // 施錠が掛かっている書庫の冊数・保守の数は出さない（解錠の鍵を持つ要求でも）。
            hidesLockedLibraryCounts: true
        )
    }

    func stop() {
        lifecycleGeneration &+= 1   // 進行中の restart を陳腐化させる
        serverTask?.cancel()   // ServiceLifecycle の graceful shutdown が走る
        serverTask = nil
        isRunning = false
        runningCore = nil
        LocalHostNames.shared.stopUpdating()
    }

    /// G8a: ホストローカル発の変更を共有サーバの EventHub へ流す（未起動なら no-op）。
    func publishLiveEvent(_ event: LiveEvent) {
        guard let hub = runningCore?.eventHub else { return }
        Task { await hub.publish(event) }
    }

    /// 稼働中の再起動。**C-③a 以降、トークン再生成はライブ化したため通常の呼び出し元はない**
    /// （将来のポート変更・ライフサイクル制御用に残置）。
    /// 旧 serverTask の graceful shutdown（runService の return = ポート解放）
    /// を待ってから start() する。stop(); start() を即時に呼ぶと、旧サーバがポートを解放する前に
    /// 同ポートへ再 bind して IOError になっていた（4.1b smoke A5）。
    private func restart() {
        let old = serverTask
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration   // この restart の世代を記録
        serverTask?.cancel()
        serverTask = nil
        isRunning = false
        Task {   // ServerController は @MainActor なので MainActor を継承する
            // runService() が完全に return = ポート解放完了まで待ってから再起動する。
            _ = await old?.value
            // await 中に手動 stop / 別 restart が割り込んでいたら世代が進んでいる。
            // その場合は再起動を覆さないよう start() をスキップする。
            guard gen == lifecycleGeneration else { return }
            start()
        }
    }
}

/// 「現在開いている ∧ リモート共有 ON」のライブラリを ServedLibrary として返す。
/// G62（spec §6.1）: スナップショットを読むだけ（MainActor を待たない）。
struct AppStateLibraryDataSource: LibraryServerDataSource {
    let directory: ServedLibraryDirectory

    init(directory: ServedLibraryDirectory = ServedLibraryPublisher.directory) {
        self.directory = directory
    }

    func servedLibraries() async -> [ServedLibrary] {
        directory.libraries(sharedRemotelyOnly: true)
    }
}
