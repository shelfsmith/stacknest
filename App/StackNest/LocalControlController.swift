// SPDX-License-Identifier: MIT
import AppKit
import Foundation
import SwiftUI
import LibraryServer
import LibraryServerAPI
import LibraryStore
import AppCore
import RemoteClient

/// 127.0.0.1 専用のローカル制御エンドポイント（CLI/MCP 用）。ネットワーク共有とは独立。
@Observable
@MainActor
final class LocalControlController {
    static let shared = LocalControlController()
    private(set) var isRunning = false
    private var serverTask: Task<Void, Never>?
    private var portRetries = 0
    private static let maxPortRetries = 2

    /// G27b 最終レビュー Fix2 → Codex 事前レビュー Blocker2: メンテナンスジョブ（整合性フルスキャン
    /// 含む）の唯一の登録先。
    ///
    /// ローカル制御は CLI/MCP（`POST .../integrity/full-scan` 等）と GUI の整合性チェック
    /// ウィンドウの**両方**が同じライブラリに対して起動しうる。加えて `ServerController`（共有
    /// ネットワークサーバ）経由でも同じライブラリに対してスキャンを起動できる ―― Blocker2 で、
    /// この 3 経路のうち `ServerController` だけが独自の `MaintenanceJobRegistry` を持っており
    /// busy 判定が割れていたことが判明した（同じ庫に 2 本のフルスキャンが並走し、片方が確定
    /// させた `damaged` を他方の遅れた `ok` で上書きしうる）。
    ///
    /// 解決として、唯一のインスタンスは `SharedMaintenanceRegistry`（中立の置き場所。理由は
    /// そちらのコメント参照）に hoist した。ここではそれをそのまま公開し、既存の参照
    /// （`LocalControlController.shared.maintenanceRegistry`、`IntegrityWindow`・`AppState` 経由）を
    /// 変更せずに済ませる。（a）`startIfEnabled()` と（b）`ServerController.start()` の両方が
    /// これを `LibraryServerCore` へ注入し、（c）`IntegrityWindow` が直接（プロセス内・HTTP を
    /// 経由せず）参照することで、「busy 判定・進捗・中断」を単一の場所に統一する。
    ///
    /// アプリプロセスの生存中ずっと 1 個だけ存在する（ローカル自動化・共有サーバのいずれも OFF
    /// でも GUI からのスキャンは登録され、ボタンの busy 判定は機能する）。
    var maintenanceRegistry: MaintenanceJobRegistry { SharedMaintenanceRegistry.shared }

    /// 外部レビュー Low 是正: `maintenanceRegistry` と同じ理由で名前付きプロパティとして
    /// 引き上げる ―― `startIfEnabled()` 内の `LibraryServerCore(...)` 呼び出しがこれを参照する
    /// ことで、実サーバを起動しないテストからも「fanout が本当に注入されているか」を検証できる。
    var maintenanceEventFanout: MaintenanceEventFanout { SharedMaintenanceRegistry.fanout }

    /// 重い要求の順番待ち。もう一方の口と同じものを注入する（`SharedRequestLoad` を参照）。
    var loadControl: RequestLoadControl { SharedRequestLoad.shared }

    /// G60 v3（spec §5.8・試用）: リモートの本の中継。記録は `ViewerRelayRegistry.shared`（App の受け渡しと同じ
    /// インスタンス）。口を起動し直すたび（設定の切り替え・ポートの取り直し）に作らず、プロセスで 1 つだけ持つ
    /// （取り次ぎの URLSession は invalidate しないので、作るたびに残ってしまう）。
    /// G60 §5.9: 中継のページは、内蔵ビューアと同じリモートのキャッシュ（`RemotePageCache.shared`・使うときに引く）から
    /// 返し、渡した本を先読みする。範囲は内蔵と同じ「開いた本を全ページ先読みする」（先読み係が取るページを選ぶたびに読む）。
    @ObservationIgnored let viewerRelay = ViewerRelayConfig(
        registry: .shared, pageCache: RemotePageCacheRelayAdapter.shared,
        wholeBookPrefetch: { RemoteCacheSettings.wholeBookPrefetch() })

    // MARK: - テスト用の継ぎ目（本番は既定のまま）

    /// 口の動き方（nil なら起動しない）。テストは UserDefaults.standard を読まずに差し替える。
    @ObservationIgnored var endpointModeProvider: @MainActor () -> LocalEndpointMode? = {
        // G60: 「ローカルコントロールを許可」が OFF でも「StackNest と読書位置を同期する」が ON なら、
        // 本専用トークンだけを受け付ける形で起動する（CLI／MCP のトークンと /local のルートは持たない）。
        LocalEndpointMode.decide(
            localAutomationEnabled: ServerPreferences.localAutomationEnabled(),
            viewerSyncEnabled: ViewerSettings.shared.syncsReadingPositionWithExternalViewer)
    }
    /// 保存されたポートを読む。テストは UserDefaults.standard に触れずに差し替える。
    @ObservationIgnored var portProvider: @MainActor () -> Int = { ServerPreferences.localControlPort() }
    /// ポート競合のときにポートを取り直して保存する。テストは呼ばれた回数を数える。
    @ObservationIgnored var portRegenerator: @MainActor () -> Int = { ServerPreferences.regenerateLocalControlPort() }
    /// 非 nil なら本物のサーバを組まずにこれを走らせる（実ポートを使わないテスト用）。
    /// 本物と同じく、取り消されたら後始末をして戻り、ポートが使われていれば EADDRINUSE を投げること。
    @ObservationIgnored var serverRunnerOverride: (@MainActor (_ port: Int, _ mode: LocalEndpointMode) async throws -> Void)?

    /// G60 §5.9: 中継の本の先読みを止める。口を止めたとき（終了も通る）と、再構成で口が起動しなくなるときに呼ぶ。
    /// テストは呼ばれた回数を数える。
    @ObservationIgnored var stopRelayPrefetch: @MainActor (ViewerRelayConfig) -> Void = { relay in
        Task { await relay.stopPrefetch() }
    }

    /// G60 §5.9: 「開いた本を全ページ先読みする」が切り替わったときに中継へ伝える（ON なら、近傍を取り終えて
    /// 止まっていた先読みを全ページで始め直す。OFF は先読み係が次の 1 枚から読むので、伝えても何も変わらない）。
    /// テストは呼ばれた回数を数える。
    @ObservationIgnored var wholeBookPrefetchChanged: @MainActor (ViewerRelayConfig) -> Void = { relay in
        Task { await relay.wholeBookPrefetchSettingChanged() }
    }
    /// G60 §5.9: 設定の切り替えの知らせ（`RemoteCacheSettings.setWholeBookPrefetch` が投げる）を受ける登録。
    @ObservationIgnored private var wholeBookObserver: (any NSObjectProtocol)?

    init() {
        // 知らせは投げた側の thread で受け、MainActor へ移してから中継へ伝える（`shared` もテストの口も同じ形）。
        wholeBookObserver = NotificationCenter.default.addObserver(
            forName: .remoteWholeBookPrefetchDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.wholeBookPrefetchChanged(self.viewerRelay)
            }
        }
    }

    func startIfEnabled() {
        guard let mode = endpointModeProvider() else { return }
        guard !isRunning else { return }
        let usedPort = portProvider()
        let run: () async throws -> Void
        if let runner = serverRunnerOverride {
            run = { try await runner(usedPort, mode) }
        } else {
            let app = makeCore(config: Self.makeConfig(port: usedPort, mode: mode, viewerRelay: viewerRelay))
                .buildApplication()
            run = { try await app.runService() }
        }
        isRunning = true
        serverTask = Task {
            do {
                try await run()
            } catch {
                // 起動失敗（ポート競合等）。cancel 由来の正常停止は除外。
                // ポート競合なら別ポートへ再採番して 1〜2 回まで自動リトライ（loopback ランダム高位ポート）。
                if !Task.isCancelled,
                   case .portInUse = ServerStartError.classify(error, port: usedPort),
                   Self.maxPortRetries > 0 {
                    await MainActor.run {
                        // 判定の後に取り消された（reload()／stop() が割り込んだ）なら、取り直さない。
                        // 後の起動はその呼び出し側が担う。
                        guard !Task.isCancelled else { return }
                        guard self.portRetries < Self.maxPortRetries else { self.isRunning = false; return }
                        self.portRetries += 1
                        _ = self.portRegenerator()
                        self.isRunning = false
                        self.startIfEnabled()   // 新ポートで再起動
                    }
                    return
                }
            }
            await MainActor.run { self.isRunning = false }
        }
    }

    /// G72 B19②: 監視フォルダの「今すぐスキャン」を、その書庫を開いている `AppState` で走らせる。
    /// 手元の口（ここ）と共有サーバ（`ServerController`）の受け口 `onScanNowRequested` が共に呼ぶ。
    static func scanWatchedFolders(libraryUUID uuid: String) {
        for state in AppState.activeInstances.allObjects
        where state.librarySettings?.libraryUUID == uuid {
            state.scanWatchedFoldersNow()
        }
    }

    /// 手元の口の `LibraryServerConfig` を組む（`startIfEnabled()` が使う。試験は受け口のつなぎを確かめる）。
    /// - Parameter defaults: 鍵と、開き直しの券の秘密を読む先（試験は使い捨ての suite を渡す）。
    static func makeConfig(port usedPort: Int, mode: LocalEndpointMode,
                           viewerRelay: ViewerRelayConfig,
                           defaults: UserDefaults = .standard) -> LibraryServerConfig {
        let allowsPathOperations = mode.enablesLocalLibraryControl
        // UserDefaults は読み書きがスレッド安全（Apple の文書）だが、SDK では Sendable でないため明示して渡す。
        nonisolated(unsafe) let secretDefaults = defaults
        return LibraryServerConfig(
            host: "127.0.0.1",
            port: usedPort,
            token: UUID().uuidString,                          // 使い捨て read（誰も使わない）
            // CLI が提示する RW。本専用トークンだけの形では持たない（多層防御。受け付けもしない）。
            editToken: mode.acceptsPrincipalTokens ? ServerPreferences.localControlToken(defaults: defaults) : nil,
            transcoder: ImageIOTranscoder(),
            defaultPageDirection: ViewerSettings.shared.pageDirection,
            onBookChanged: { uuid, bookID in
                // G62（spec §6.3）: 通知ごとに MainActor の Task を作らず、まとめて反映する。共有 EventHub への
                // 橋渡し（G8a Task 6）も、まとめた反映の後に今と同じ数だけ出す。
                ExternalChangeCoalescer.shared.note(book: bookID, in: uuid, origin: .localControl)
            },
            onLibrarySettingsChanged: { uuid in
                Task { @MainActor in
                    for state in AppState.activeInstances.allObjects
                    where state.librarySettings?.libraryUUID == uuid {
                        // G24: ここは CLI / MCP（ローカルコントロール）経由の設定変更を受ける。
                        // 反映する設定が ServerController 側より少なく漏れていたため揃えた。
                        // ロックの漏れは実害があり、施錠しても servedLibraries() が
                        // isLocked: false を返し続けていた（＝配信上は無施錠のまま）。
                        state.librarySettings?.reloadStampDefinitions()
                        state.librarySettings?.reloadCustomLabels()
                        state.librarySettings?.reloadWatchedFolders()
                        state.reloadFolderWatcher()
                        state.librarySettings?.reloadGeneralSettings()
                        state.librarySettings?.reloadLockSettings()
                    }
                    ServerController.shared.publishLiveEvent(.settingsChanged(library: uuid))
                }
            },
            // G16 A3: resultingItemURL を返す（サーバー側 trashTracker が記録し、restore が
            // それだけを使ってファイルを元へ戻す。クライアント供給パスは使わない＝セキュリティ修正）。
            trashFile: { url in
                var out: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &out)
                return out as URL?
            },
            onLibraryStructureChanged: { uuid in
                // G62（spec §6.3）: まとめて反映する（全体の読み直しは 1 回の反映につき 1 回）。橋渡しも今と同じ数。
                ExternalChangeCoalescer.shared.noteStructure(in: uuid, origin: .localControl)
            },
            apiOnly: true,  // ローカルエンドポイントはアプリ Web UI を載せず API ドキュメント(Redoc)のみ
            adminTier: true, // B1: ローカルコントロール(loopback)= admin。CLI/MCP は add/trash/ロック/グローバル設定が可能
            // G72 B19②: 手元の口（CLI／MCP）でも監視フォルダの今すぐスキャン・取り込み直しを受ける。
            // 受け口が無いと scan-now・import-existing は 501 になる。
            onScanNowRequested: { uuid in
                Task { @MainActor in LocalControlController.scanWatchedFolders(libraryUUID: uuid) }
            },
            sweepRuntimeTempOnStartup: true,  // G21 #6-2: 実サーバ起動経路のみ古い temp を掃除
            // G27b Task7: /local/libraries/open,close はローカル制御(127.0.0.1)にのみ生やす。
            // ServerController（共有サーバ）はこのフラグを立てない ―― それが唯一のゲート
            // （詳細は LibraryServerConfig.enableLocalLibraryControl のコメント）。
            // G60: 本専用トークンだけの形では /local のルートを生やさない。
            enableLocalLibraryControl: mode.enablesLocalLibraryControl,
            openLibrary: { url in try await Self.openLibrary(at: url) },
            closeLibrary: { uuid in try await Self.closeLibrary(uuid: uuid) },
            finderTagSyncStatus: { uuid in await Self.finderTagSyncStatus(uuid: uuid) },
            resyncFinderTags: { uuid in await Self.resyncFinderTags(uuid: uuid) },
            setFinderTagSyncField: { uuid, field in await Self.setFinderTagSyncField(uuid: uuid, field: field) },
            renameFiles: { uuid, body in await Self.renameFiles(uuid: uuid, body: body) },
            // G60: ローカルの書庫の本の参照ファイルはこの口を指す（アプリが直接発行したトークン）。
            viewerTokens: ViewerTokenStore.shared,
            viewerTokenIssuer: .localEndpoint,
            acceptsPrincipalTokens: mode.acceptsPrincipalTokens,
            // 手元の口はクエリの鍵を受けない（CLI・MCP・外部ビューアはヘッダで鍵を送り、イベントの購読もしない）。
            acceptsQueryCredential: false,
            // G60 v3（spec §5.8・試用）: リモートの本を中継する（本専用トークンだけの形でも、全権の形でも）。
            viewerRelay: viewerRelay,
            // ファイルの場所を指定する操作（本の追加・再リンク・監視フォルダの追加と変更）は、全権の形でだけ許す
            // （この口の admin は Mac の持ち主と同じ）。本専用トークンだけの形では許さない。
            allowsPathOperations: { allowsPathOperations },
            // 手元の口は、この口を指す 3 つの authority（`Host`）だけを受ける。ブラウザからの要求
            // （`Origin` あり・`Sec-Fetch-Site` が `same-origin`・`none` 以外）も断る（`EndpointGateMiddleware`）。
            allowedAuthorities: ["127.0.0.1:\(usedPort)", "localhost:\(usedPort)", "[::1]:\(usedPort)"],
            // 手元の口は、施錠した書庫の冊数・保守の数をそのまま出す（CLI の一覧と保守の表示が使う）。
            hidesLockedLibraryCounts: false,
            // 外部ビューアからの開き直しの頼み。券の秘密は要求のたびに読み、無ければ作らない（どの券も通らない）。
            // 設定も要求のたびに `ViewerReopenCoordinator` が読むので、切り替えに口の起動し直しは要らない。
            viewerReopen: ViewerReopenEndpoint(
                signer: {
                    ServerPreferences.viewerReopenSecretIfPresent(defaults: secretDefaults)
                        .map(ViewerReopenTicketSigner.init(secret:))
                },
                reopen: { await ViewerReopenCoordinator.shared.handle($0) })
        )
    }

    /// 本物のローカル制御サーバの core を組む（口は開かない。試験は共有するもののつなぎを確かめる）。
    func makeCore(config: LibraryServerConfig) -> LibraryServerCore {
        // 外部レビュー Low 指摘の是正: `SharedMaintenanceRegistry` のコメントは以前から
        // 「`ServerController`／`LocalControlController` はどちらも `maintenanceRegistry:` と
        // `maintenanceEventFanout:` の両方を注入する」と書いていたが、実際に両方注入していたのは
        // `ServerController` だけで、ここ（`LocalControlController`）は `maintenanceEventFanout:`
        // を渡していなかった。コメントが主張する挙動と実装が食い違ったまま放置される状態そのものが
        // このブランチの最大の回帰（G27b Fix3 の「進捗/完了 SSE が届かない」バグ）を招いた原因なので、
        // 実害が無いからと見送らず実装をコメントに合わせる。
        //
        // 安全性: このコアの `/events` を購読するクライアントは存在しない（ローカル制御の整合性
        // ウィンドウ・CLI・MCP はいずれも `maintenance/status` のポーリングで進捗を見ており、
        // `RemoteLibraryState` のような SSE 購読者はローカル制御には無い）。`EventHub.publish`
        // （`Sources/LibraryServer/EventHub.swift`）は `subscribers` 辞書を走査して該当者にだけ
        // yield するだけで、購読者が 0 件なら for ループは何もせず、バッファリングも保持も一切
        // 行わない ―― 購読されない publish は文字どおりの no-op である。よって
        // `maintenanceEventFanout` を注入しても、このコアの eventHub 経由でイベントが漏れる・
        // 蓄積する副作用は生じない。
        // G62: データソースは ServedLibraryPublisher.directory（プロセスで 1 つ）を読むだけ。
        LibraryServerCore(config: config, dataSource: AllOpenLibrariesDataSource(),
                          maintenanceRegistry: maintenanceRegistry,
                          maintenanceEventFanout: maintenanceEventFanout,
                          loadControl: loadControl)
    }

    func stop() {
        // 待ちの途中の再起動も取り消す（終了した後にサーバを起こさない）。
        pendingRestart?.cancel()
        pendingRestart = nil
        serverTask?.cancel()
        serverTask = nil
        isRunning = false
        portRetries = 0
        // G60 §5.9: 口を止めたら中継の本の先読みも止める（StackNest の終了もここを通る）。
        stopRelayPrefetch(viewerRelay)
    }

    /// `reload()` の再起動の鎖の末尾。次の `reload()` はこれを待ってから動く。
    private var pendingRestart: Task<Void, Never>?

    /// 試験用: 待ちの途中の再起動の Task（読み取りだけ）。`stop()` が取り消した後に走り終えるのを待つために使う。
    var pendingRestartForTesting: Task<Void, Never>? { pendingRestart }

    /// 設定変更（有効/無効・トークン再生成・読書位置の同期）後の再構成。
    /// 旧 serverTask の graceful shutdown（runService の return = ポート解放）を待ってから
    /// 起動し直す。stop(); start() を即時に呼ぶと旧サーバがポート解放前に同ポートへ再 bind して
    /// IOError になる（ServerController.restart() と同じ対策・4.1b smoke A5）。
    ///
    /// G60 最終レビュー I-1: 立て続けに呼ばれても直列に動かす。以前は 2 回目の呼び出しが
    /// 「旧サーバ無し」と見てすぐ起動し、まだポートを持っている 1 回目の旧サーバと競合して
    /// ポートを取り直していた（書き出し済みの参照ファイルが古いポートを指したまま使えなくなる）。
    /// 各呼び出しは前の再起動を待ち、その再起動が立てたサーバも止めて待ってから起動する。
    func reload() {
        // G60 §5.9: 再構成の後に口が起動しない（同期とローカルコントロールの両方が OFF）なら、先読みも止める。
        // 口が起動し直すなら止めない（中継の記録はメモリに残り、ビューアは同じ口で読み続けられる）。
        if endpointModeProvider() == nil { stopRelayPrefetch(viewerRelay) }
        let old = serverTask
        let previous = pendingRestart
        serverTask?.cancel()
        serverTask = nil
        isRunning = false
        portRetries = 0
        pendingRestart = Task {   // @MainActor を継承
            // stop() でこの再起動が取り消されたら、待っている前の再起動も取り消す。
            await withTaskCancellationHandler {
                await previous?.value
            } onCancel: {
                previous?.cancel()
            }
            _ = await old?.value
            // 前の再起動（またはポート競合の取り直し）が立てたサーバも止め、ポートを放すまで待つ。
            while let started = serverTask {
                started.cancel()
                serverTask = nil
                isRunning = false
                _ = await started.value
            }
            // stop() で取り消されたら起動しない。
            guard !Task.isCancelled else { return }
            portRetries = 0
            startIfEnabled()
        }
    }

    // MARK: - G27b Task7: ローカル制御からのライブラリ開閉

    /// レビュー修正（G27b Task7 fixup）: 同一パスへの同時 open 要求の直列化。
    ///
    /// `openLibrary(at:)` はウィンドウが実際に開き `AppState` が `activeInstances` に現れるまで
    /// 最大 2.5s、50ms 刻みで `await Task.sleep` する。その await のたびに MainActor を手放すため、
    /// 待っている間に**同じパスへの 2 本目の open 要求**が来ると、まだ `activeInstances` に
    /// 現れていない（＝「既に開いている」判定に引っかからない）ため `openWindowAction` を
    /// もう一度呼んでしまう。
    ///
    /// 実害の調査結果（Codex レビュー指摘への回答）: **2 つ目の `AppState`・DB・FolderWatcher が
    /// 実際に生成されることは無い。** `LibraryWindowContainer.openBundleIfNeeded()` は
    /// `OpenLibraryRegistry.shared.register(bundleURL)` の判定 → `AppState` 生成 → `openBundle()`
    /// （DB open・`finishOpening()` 内の `activeInstances.add(self)` と `reloadFolderWatcher()` を含む）
    /// まで**内部に `await` を一切含まない**（`register`/`acquire` は同期メソッド、`openBundle()` は
    /// 非 async の `throws` 関数）。Swift の協調スケジューリングでは、suspension point の無い
    /// MainActor 上のコードは他の MainActor Task に横入りされない——つまり 2 つのウィンドウが両方
    /// `.onAppear` で `openBundleIfNeeded()` を起動しても、片方が `register()` から
    /// `reloadFolderWatcher()` まで**丸ごと 1 つの atomic 単位**として先に完走し、
    /// もう一方は起動した時点で必ず `register() == false` を見て `AppState` を作る前に
    /// `dismiss()` する。したがって DB 二重書き込み・監視フォルダの二重取込・二重バックアップは
    /// 起こり得ない——実害はウィンドウが一瞬多重に生成されて畳まれる「ちらつき」のみ。
    ///
    /// とはいえ、この安全性は `openBundleIfNeeded()` 側の実装詳細（内部に await が無いこと）に
    /// 暗黙に依存しており壊れやすいため、ここでも同時 open を明示的に直列化する
    /// ―― 2 本目以降は `openWindowAction` を呼ばず、進行中の 1 本目の結果（Task）を待って
    /// 同じ uuid を返す。
    ///
    /// キーは `standardizedFileURL.path`。`AppState.bundleURL` との一致判定・
    /// `OpenLibraryRegistry` の正規化と同じ基準に揃えている（symlink 解決はしない）。
    /// これ以上厳密な正規化（`resolvingSymlinksInPath()` 等）をここだけに入れると、
    /// 「直列化はされるが `OpenLibraryRegistry` は別物として扱う」という新たな不整合を生むため、
    /// 既存の正規化粒度に意図的に合わせている。
    private static var inFlightOpens: [String: Task<String, Error>] = [:]

    /// テスト専用の注入フック。非 nil ならウィンドウ実体・`WindowBridge` を経由せずこの closure を
    /// 呼ぶ。本番は常に nil。実 `NSWindow` を作れない App-target テストから、`inFlightOpens` による
    /// 直列化ロジック（同一パスへの同時 open が「ウィンドウを開く」動作を 1 回しか起こさないこと）
    /// だけを検証するための唯一の注入点（`App/StackNestTests/LocalControlControllerOpenSerializationTests.swift`）。
    static var testOpenWindowHook: ((URL) -> Void)?

    /// `POST /local/libraries/open` の実装。既存の GUI ウィンドウ経路（openWindow(value:)）に乗せる
    /// ―― こうすることでロック取得（LibraryOpenLockManager）・初回起動・ウィンドウ再利用・状態復元が
    /// すべて既存のコードパス（StackNestApp.swift の LibraryWindowContainer）で処理される。
    /// 施錠庫でもここでは何もしない（解錠画面が出るだけ・G27c でインライン化済みのためアプリは終了可能）。
    ///
    /// 既に開いている庫（AppState.activeInstances に bundleURL が一致する状態がある）なら、
    /// 新規ウィンドウを開かずその UUID をそのまま返す。同一パスへの同時呼び出しは直列化する
    /// （`inFlightOpens` を参照）。
    @MainActor
    static func openLibrary(at url: URL) async throws -> String {
        let standardized = url.standardizedFileURL
        let key = standardized.path

        if let existing = AppState.activeInstances.allObjects.first(where: {
            $0.bundleURL.standardizedFileURL.path == key
        }), let settings = existing.librarySettings {
            return settings.ensureLibraryUUID()
        }

        // 同じパスへの open が既に進行中なら、新規ウィンドウは開かずその結果を待つ。
        // ここから inFlightOpens への読み書きは await を挟まないため、2 本の呼び出しが
        // 「同時」に来ても片方が必ず先に Task を登録し終えてからもう片方が参照する
        // （MainActor 上の非 suspending なコードは横入りされない）。
        if let inFlight = inFlightOpens[key] {
            return try await inFlight.value
        }

        let task = Task<String, Error> { @MainActor in
            defer { inFlightOpens[key] = nil }   // 成功・失敗・タイムアウトいずれでも必ず解放する
            return try await Self.performOpen(at: standardized)
        }
        inFlightOpens[key] = task
        return try await task.value
    }

    /// `openLibrary(at:)` の直列化ラッパから 1 回だけ呼ばれる実体。
    /// パス検証 → openWindowAction → AppState 登録待ちポーリングを行う。
    @MainActor
    private static func performOpen(at standardized: URL) async throws -> String {
        // ウィンドウを開く前にパスの妥当性を確認する（不正パスで空ウィンドウを開いてから
        // 失敗させない ―― 「存在しない/非対応パスはクリーンに失敗する」という要件のため）。
        do {
            try LibraryBundle(url: standardized).validate()
        } catch {
            throw LocalLibraryControlError.invalidPath(standardized.path)
        }

        if let testHook = Self.testOpenWindowHook {
            testHook(standardized)
        } else {
            guard let openWindowAction = WindowBridge.shared.openWindowAction else {
                // Bridge ウィンドウのマウント前（起動直後のごく短い window）。
                throw LocalLibraryControlError.bridgeUnavailable
            }
            openWindowAction(value: standardized)
        }

        // AppState の生成・librarySettings のロードは非同期
        // （LibraryWindowContainer.openBundleIfNeeded → AppState.openBundle）。
        // LibraryWindowContainer 自身も librarySettings 到達を最大 50 回 × 50ms = 2.5s ポーリングして
        // いるのに倣う（同じ待ち幅に揃える）。
        for _ in 0..<50 {
            if let match = AppState.activeInstances.allObjects.first(where: {
                $0.bundleURL.standardizedFileURL.path == standardized.path
            }), let settings = match.librarySettings {
                return settings.ensureLibraryUUID()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw LocalLibraryControlError.timeout
    }

    /// `POST /local/libraries/close` の実装。該当 UUID のライブラリウィンドウを閉じる。
    /// NSWindow.close() を呼ぶだけで、後片付け（appState?.closeBundle() / ロック解放 /
    /// OpenLibraryRegistry からの登録解除）は StackNestApp.swift の .onDisappear が担う
    /// ―― ユーザーが手動でウィンドウを閉じたときと全く同じ経路（特別扱いを追加しない）。
    @MainActor
    static func closeLibrary(uuid: String) async throws {
        guard let match = AppState.activeInstances.allObjects.first(where: {
            $0.librarySettings?.libraryUUID == uuid
        }) else {
            throw LocalLibraryControlError.notFound
        }
        let path = match.bundleURL.standardizedFileURL.path
        let indexes = Self.windowIndexesToClose(
            bundleURLs: NSApp.windows.map(\.stacknestBundleURL), bundlePath: path)
        guard !indexes.isEmpty else {
            throw LocalLibraryControlError.notFound
        }
        let windows = NSApp.windows
        for i in indexes where i < windows.count { windows[i].close() }

        guard await Self.waitUntilLibraryClosed(uuid: uuid) else {
            throw LocalLibraryControlError.timeout
        }
    }

    /// 閉じるべき窓の添字を選ぶ。**`NSWindow` を作らずに検証できるよう純粋関数に切り出してある**
    /// （App ターゲットのテストで実 `NSWindow` を作るとテストホストが落ちる）。
    ///
    /// ★ **`first` で 1 個だけ拾ってはいけない。**`stacknestBundleURL`（associated object）は
    /// **窓が閉じても消えず**、`WindowGroup` は窓を保持・再利用するため、一度閉じた庫の窓が
    /// 同じ関連付けを持ったまま `NSApp.windows` に残る。`first` だと 2 回目以降は
    /// **既に閉じた古い窓**を掴んで `close()` が no-op になり、生きている窓は開いたままになる
    /// （2026-08-24 実測: アプリ起動後 1 回目の close だけ効き、2 回目以降は 3/3 で失敗した）。
    /// 一致する窓を**全部**返す。閉じ済みの窓へ `close()` を呼んでも無害。
    nonisolated static func windowIndexesToClose(bundleURLs: [URL?], bundlePath: String) -> [Int] {
        bundleURLs.enumerated().compactMap { index, url in
            url?.standardizedFileURL.path == bundlePath ? index : nil
        }
    }

    /// 庫が本当に閉じたかを待つ。閉じたら true、待ち切れなければ false。
    ///
    /// ★ **確認せずに成功を返していたのが被害を大きくした。**CLI/MCP には「閉じました」と
    /// 表示されるのに庫は開いたままで、呼び出し側は閉じたつもりで次の操作に進む。
    /// `closeBundle()` は `activeInstances` から自分を外すので（`AppState.swift:536`）、
    /// **登録が消えたこと**が「窓が閉じて後始末まで走った」ことの証拠になる。
    static func waitUntilLibraryClosed(uuid: String, attempts: Int = 50) async -> Bool {
        for _ in 0..<attempts {
            let stillOpen = await MainActor.run {
                AppState.activeInstances.allObjects.contains { $0.librarySettings?.libraryUUID == uuid }
            }
            if !stillOpen { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)   // 50 × 50ms = 2.5s（open と同じ待ち幅）
        }
        return false
    }

    // MARK: - G39: Finder タグ同期（CLI/MCP からの状態確認と手動再照合）

    /// UUID からアプリが開いている庫の `AppState` を引く。開いていなければ nil。
    @MainActor
    private static func appState(libraryUUID uuid: String) -> AppState? {
        AppState.activeInstances.allObjects.first { $0.librarySettings?.libraryUUID == uuid }
    }

    /// `GET /local/libraries/:uuid/finder-tags` の実装。
    ///
    /// **アプリが持っている値をそのまま映す**（DB から組み直さない）。「走行中か」
    /// はアプリ側にしか無い状態で、別経路で再現しようとすると必ずずれる。
    /// `locked` は互換のために残す項目で、常に false。ここに来るのはルート側
    /// （LibraryServerCore.swift の resolver.resolve）で施錠の門を通った要求だけなので、
    /// 画面の解錠の状態（`needsUnlock`）は映さない。施錠したまま開いた庫は、保存された項目を
    /// ここで読み込む（`loadFinderTagSyncFieldIfNeeded`。同期は始めない）。
    @MainActor
    static func finderTagSyncStatus(uuid: String) -> FinderTagSyncStatusReply? {
        guard let state = appState(libraryUUID: uuid) else { return nil }
        // A library opened locked has not read its saved field yet; read it without starting a sync.
        state.loadFinderTagSyncFieldIfNeeded()
        return FinderTagSyncStatusReply(field: state.finderTagSyncField,
                                        running: state.isFinderTagSyncRunning,
                                        locked: false)
    }

    /// `PUT /local/libraries/:uuid/finder-tags` の実装。
    ///
    /// **`AppState.setFinderTagSyncField` をそのまま呼ぶ**（設定シートの Picker と同じ 1 本）。
    /// 前回同期値の全消しはその先の `FinderTagSyncSetting.update` の中だけで起きる。
    @MainActor
    static func setFinderTagSyncField(uuid: String, field: String?) async -> FinderTagSyncStatusReply? {
        guard let state = appState(libraryUUID: uuid) else { return nil }
        // **待つ**（走行中の同期が止まってから設定が変わる）。待たずに応答を組むと、
        // 変えたつもりの項目ではなく古い項目を返してしまう。
        await state.setFinderTagSyncField(field)
        // `locked` は状態の応答と同じく常に false（ルート側で施錠の門を通った後）。
        return FinderTagSyncStatusReply(field: state.finderTagSyncField,
                                        running: state.isFinderTagSyncRunning,
                                        locked: false)
    }

    /// `POST /local/libraries/:uuid/finder-tags/resync` の実装。
    ///
    /// **メニューの「Finder タグを再照合」と同じ 1 本を呼ぶ**（`trigger: .manual`）。
    /// 二重起動の抑止もバナーも、そちらに入っているものがそのまま効く。
    /// 施錠の門だけは rename-files と同じくルート側（LibraryServerCore.swift の resolver.resolve）で
    /// 書庫の鍵を確かめ済みなので、`lockAlreadyVerified: true` で画面の解錠の状態を見ない
    /// （見ると、鍵を持つ CLI/MCP からの呼び出しが画面を解錠するまで断られる）。
    @MainActor
    static func resyncFinderTags(uuid: String) async -> FinderTagResyncReply? {
        guard let state = appState(libraryUUID: uuid) else { return nil }
        state.loadFinderTagSyncFieldIfNeeded()
        let field = state.finderTagSyncField
        return await withCheckedContinuation { continuation in
            let start = state.startFinderTagSync(trigger: .manual, lockAlreadyVerified: true) { outcome in
                continuation.resume(returning: FinderTagResyncReply(
                    status: FinderTagSyncStart.started.rawValue,
                    field: field,
                    updatedInLibrary: outcome.updatedInLibrary,
                    updatedInFinder: outcome.updatedInFinder,
                    skippedTags: outcome.skippedTags,
                    skippedBooks: outcome.skippedBooks,
                    indexingDisabledVolumes: outcome.indexingDisabledVolumes,
                    failure: outcome.failure))
            }
            // 始まらなかったときは completion が呼ばれないので、ここで一度だけ返す。
            // 始まったときは completion 側が返すので**ここでは返さない**（二重 resume は crash）。
            if start != .started {
                continuation.resume(returning: FinderTagResyncReply(status: start.rawValue, field: field))
            }
        }
    }

    // MARK: - G47: メタデータでのファイル名変更（ローカル制御専用）

    /// `POST /local/libraries/:uuid/rename-files` の実装。
    ///
    /// **判断は `BookRenamePlanner` に任せる**（GUI のシートと同じ 1 本）。
    /// ここがやるのは、庫を見つける・施錠を見る・材料を DB から集める・
    /// `apply` のときだけ実行する、の 4 つだけ。
    @MainActor
    static func renameFiles(uuid: String, body: RenameFilesRequest) async -> RenameFilesReply? {
        guard let state = appState(libraryUUID: uuid),
              let settings = state.librarySettings,
              let database = state.database else { return nil }

        // 施錠庫のゲートはルート側（LibraryServerCore.swift の resolver.resolve）で
        // 既にかかっている（有効なライブラリトークンが無ければ 403）。ここで
        // `state.isUnlocked`（GUI 専用の状態）を重ねて見ると二重の門になり、
        // トークンを持つ CLI/MCP からの呼び出しが常に断られてしまう。

        let raw: String
        if let f = body.format {
            raw = f
        } else {
            raw = FilenameFormatPresetLogic.defaultFormat(
                in: settings.filenameFormatPresets,
                defaultID: body.presetID ?? settings.defaultFilenameFormatPresetID)
        }
        guard let format = try? FilenameFormat(raw: raw) else {
            return RenameFilesReply(status: "badFormat")
        }

        let rows: [BookRow]
        let widths: [String: Int]
        do {
            rows = try database.bookRows(ids: body.ids)
            let seriesNames = rows.compactMap { $0.series }.filter { !$0.isEmpty }
            widths = VolumeWidth.widths(fromMaxVolumes: try database.maxVolumeBySeries(seriesNames))
        } catch {
            // 書式は正しいのに書式のせいにしない。DB/ディスクの障害は "failed" ＋理由で返す
            // （"badFormat" のままだと呼び出し側が「フォーマット文字列を直せば直る」と誤解する）。
            return RenameFilesReply(status: "failed", failure: error.localizedDescription)
        }
        let presentIDs = Set(rows.map(\.id))
        var seenMissing: Set<Int> = []
        let missing = body.ids.filter { id in
            !presentIDs.contains(id) && seenMissing.insert(id).inserted
        }

        let plan = BookRenamePlanner.plan(
            books: rows.map { $0.toRecord() },
            format: format,
            bookTypeLabels: settings.bookTypeLabelOverrides,
            volumeWidths: widths,
            oldFileExists: { FileManager.default.fileExists(atPath: $0) },
            fileExists: { FileManager.default.fileExists(atPath: $0) })

        guard body.apply else {
            // 計画のみ。**ここで返る限りファイルは 1 バイトも動いていない。**
            return RenameFilesReply(
                status: "ok", applied: false,
                rows: plan.map { RenamePlanRowDTO(id: $0.id, oldName: $0.oldName,
                                                  newName: $0.newName, status: $0.status.rawValue) },
                missingIDs: missing, renamed: 0,
                skipped: plan.filter { $0.status != .ok }.count)
        }

        // 早期 return と合わせて二重の守り。`guard body.apply` を消しても
        // ここで空になるので、ファイルは動かない。
        let result = BookRenameExecutor.apply(
            rows: BookRenamePlanner.rowsToApply(plan: plan, apply: body.apply)
        ) { id, newPath in
            try database.updateBookPath(id: id, newPath: newPath)
        }
        let failureByID = Dictionary(uniqueKeysWithValues: result.failed.map { ($0.id, $0.reason) })
        let dtoRows = plan.map { row in
            RenamePlanRowDTO(id: row.id, oldName: row.oldName, newName: row.newName,
                             status: row.status.rawValue, failure: failureByID[row.id])
        }
        try? state.refreshDisplayedBooks()
        ServerController.shared.publishLiveEvent(.structureChanged(library: uuid))
        return RenameFilesReply(status: "ok", applied: true, rows: dtoRows, missingIDs: missing,
                                renamed: result.applied,
                                skipped: plan.count - result.applied)
    }
}
