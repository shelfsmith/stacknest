// SPDX-License-Identifier: MIT
import AppCore
import AppKit
import EPUBAdapter
import Foundation
import LibraryServerAPI
import LibraryStore
import Observation
import RemoteClient
import os

/// G12b-3b: メンテナンスジョブ（メタデータ補完・表紙圧縮）の進捗表示用 UI 状態。
struct MaintenanceUIState: Equatable {
    let job: String
    var done: Int
    var total: Int
}

/// Phase 4.2b-1: リモートライブラリ 1 個分の閲覧状態。
/// ローカルの AppState に相当する軽量モデル（書き込みはせず読み取り+進捗 POST のみ）。
@Observable
@MainActor
final class RemoteLibraryState {
    /// G12b-3b Task 1: reload() 失敗時の切り分け用ログ（activeBatchCount の文脈を残す）。
    private static let reloadLog = Logger(subsystem: "app.shelfsmith.stacknest", category: "RemoteReload")
    /// G48-3: リモート・テキスト EPUB のダウンロード/オープン失敗用ログ（bookID のみ・タイトル/パスは出さない）。
    private static let epubLog = Logger(subsystem: "app.shelfsmith.stacknest", category: "RemoteEPUB")
    /// G74 Task 3b: リモートの本を開く途中の取り消し（debug の 1 行だけ）。
    private static let openLog = Logger(subsystem: "app.shelfsmith.stacknest", category: "RemoteOpen")
    /// G54-S3e（spec §2.5）: リモートの表紙候補・項目画像の失敗を記録する（以前は try? で握り潰していた）。
    private static let coverLog = Logger(subsystem: "app.shelfsmith.stacknest", category: "RemoteCover")
    /// この窓で施錠した後、鍵を受け取れなかった理由（`logSummary` の 1 行だけ。パスワードは出さない）。
    private static let lockLog = Logger(subsystem: "app.shelfsmith.stacknest", category: "RemoteLock")

    /// G54-S3e: ログに出してよいエラーの要約。`RemoteClientError` は種類だけ（`badRequest` はサーバの文言を出さない）、
    /// それ以外は型・ドメイン・コードだけ（パス・題名を含みうる文字列化はしない）。
    private static func logSummary(_ error: any Error) -> String {
        if let e = error as? RemoteClientError {
            if case .badRequest = e { return "badRequest" }
            // G76: 文は利用者のパターンを含みうるので出さない（code だけ）。
            if case .searchQuery(let code, _) = e { return "searchQuery(\(code))" }
            if case .forbiddenWithReason(let code, _) = e { return "forbiddenWithReason(\(code))" }
            if case .limited(let code, _, _) = e { return "limited(\(code))" }
            return String(describing: e)
        }
        let ns = error as NSError
        return "\(type(of: error)) \(ns.domain)#\(ns.code)"
    }

    let client: RemoteLibraryClient
    let serverID: UUID
    let libraryUUID: String
    var libraryName: String
    var locked: Bool
    var libraryToken: String?

    /// Phase 4.2c-2: ウィンドウ生成時に注入される resume 意図。最初の本一覧ロード成功後に
    /// 1 回だけ消費し、該当本を（resume なら続き確認なしで）開く。
    var pendingOpenBookID: (id: Int, resume: Bool)?

    /// Phase 4.2b-2 Task 4: オフライン保存ストア（既定の Application Support ベース。G74 最終レビュー: 試験は一時フォルダのものを渡す）。
    private let offlineStore: OfflineStore

    /// G54-S3e（spec §2.1-6）: 巻送りの判定で取った次の巻の manifest（本の ID と組・1 回限り）。
    /// `openViewer` はそれが同じ本のものなら取り直さずに使う。
    @ObservationIgnored private var manifestHandoff = OneShotHandoff<ManifestDTO>()

    /// テスト専用フック（`LocalControlController.testOpenWindowHook` と同じ趣旨）: `manifestHandoff` は
    /// `private` なので、実 `NSWindow`・実ネットワークを経由せずに「`openViewer` が早期 return でも
    /// 預かりを片付けること」を検証するためだけの唯一の注入点。本体では使わない
    /// （`App/StackNestTests/RemoteManifestHandoffTests.swift`）。
    func testPutManifestHandoff(bookID: Int, value: ManifestDTO) {
        manifestHandoff.put(id: bookID, value: value)
    }
    func testTakeManifestHandoff(bookID: Int) -> ManifestDTO? {
        manifestHandoff.take(id: bookID)
    }

    /// オフライン DL/削除のたびに &+=1 する観測カウンタ。
    /// OfflineStore はディスクから読むため SwiftUI が直接観測できない。
    /// ビュー body で参照させ、ダウンロード済みバッジを再評価させるためのトリガ。
    var downloadedVersion = 0

    /// G4b: 表紙書き込み（setRemoteCover / setRemoteExternalCover）ごとに増える版数。
    /// 詳細ペイン表紙ビューの identity に注入し、外部画像の差し替え等でメタ（coverImageName）が
    /// 不変でも再描画/再取得させる。downloadedVersion はダウンロード等でも増えるため、
    /// 表紙のちらつきを避けて専用カウンタとする。
    var coverVersion = 0

    /// G10: 詳細ペインの表紙表示トグル（per-browser・このウィンドウ専用・既定 true）。
    /// ツールバーボタンで切り替え、DetailPaneView(showCover:) に注入する。
    var showDetailCover = true

    /// Phase 4.2b-1b-1 Task 3: 表示モード + per のグローバル設定（UserDefaults 永続）。
    private let prefs: RemoteBrowsePreferences

    /// books が更新されるたびに増えるカウンタ。表コーディネータが reloadData の要否判定に使う
    /// （ソートのみの並べ替えで件数・先頭が一致しても確実に再描画）。
    private(set) var booksVersion = 0

    /// G16 E1: ユーザー操作由来のリセット（filter/sort/sidebar/mode/search）でのみ増える版数。
    /// reload(clearFirst: true) でのみ bump し、liveReload()・loadMore（append）・
    /// reload(clearFirst: false)（一括編集後の位置保持リカバリ）では bump しない。
    /// RemoteBookTable が観測して、無限スクロール後にフィルタで件数が減った際に
    /// スクロール位置/選択が旧・空の末尾に取り残される不具合（G16 バグ E）を防ぐため、
    /// このバージョンが変化したときだけ先頭へ scrollRowToVisible(0) する。
    private(set) var listScrollResetVersion = 0
    var books: [BookListItemDTO] = [] {
        didSet {
            booksVersion += 1
            // G4c: サーバ coverVersion を bookID→version へ派生（表紙キャッシュの版鍵に使う）。
            coverVersionByID = Dictionary(books.compactMap { d in d.coverVersion.map { (d.id, $0) } },
                                          uniquingKeysWith: { first, _ in first })
        }
    }
    /// G4c: 各本の表紙版トークン（サーバ coverVersion）。表紙キャッシュ鍵に注入し、サーバ表紙変更へ追従。
    private var coverVersionByID: [Int: String] = [:]

    /// 表示中の列から算出した、サーバへ要求する追加フィールド。RemoteBookTable のコーディネータが
    /// 表が出たときと列が変わったときに `requestFields(_:)` で更新する。
    private(set) var requestedFields: Set<String> = []
    var total = 0
    /// G14: サイドバー用の安定なライブラリ総数（現在 scope の total とは別）。
    var libraryTotal: Int = 0
    /// G14: サイドバー用の最近件数。
    var recentCount: Int = 0
    /// G14: サーバ側 recent_days 設定値（バッジと .recent scope の一覧取得の両方に使う。既定 14）。
    var recentDaysSetting: Int = 14
    var page = 1
    var per: Int
    var query = "" {
        // G76: 検索欄が変わったら、失敗した語の覚え（送り直さないための）を捨てる。
        didSet {
            guard query != oldValue else { return }
            failedSearch = nil
            queryVersion += 1
        }
    }
    /// 検索欄が変わるたびに進む番号。元の語に戻しても一致しないので、間に変わったことが分かる。
    /// 画面はこの番号の変化で読み直しを予約する（語を比べると、1 回の画面の更新の間に元へ戻った変化を見落とす）。
    private(set) var queryVersion = 0
    /// 今の一覧を取った（取りに行っている）ときの `queryVersion`。`queryVersion` と違う間は、検索欄が変わってから
    /// 読み直すまでの間（`RemoteLibraryView` が `queryVersion` の変化で `scheduleSearchReload` を呼ぶ。`query` を変える所を
    /// 足すときは、読み直しも必ず呼ぶ）。その間に、別の語の続きを足さない。
    @ObservationIgnored private var listQueryVersion = 0
    /// G76: 検索欄の正規表現のエラー（サーバが Accept-Language で訳した文）。赤い帯（`errorText`）とは別に、
    /// 検索欄の近くに出す。直した語が通ると nil に戻る。
    private(set) var searchError: String?
    /// G76: 最後にサーバが受け付けた検索語。エラーの表示中の取り直し（棚・絞り込み・ページ）はこの語で行う。
    private(set) var acceptedSearchQuery = ""
    /// G76: 失敗した検索語と文。検索欄がこの語のままの間は送り直さない（`query` が変われば消える）。
    @ObservationIgnored private var failedSearch: (query: String, message: String)?
    var sortKey = "title"
    var ascending = true
    var isGrid = false
    var selection: Int? = nil
    var errorText: String? = nil
    /// G60 v3: 外部ビューアが本を読み込まなかったときのお知らせ（従来の開き方のボタン付き）。
    var viewerNotice = NoticeSlot()
    /// G12b-3b: 実行中メンテナンスジョブの進捗（nil = 実行中なし）。SSE `.maintenanceProgress` で更新。
    var maintenanceJob: MaintenanceUIState? = nil
    /// G12b-3b: メンテナンス完了メッセージ（アラート表示 → OK で nil に戻す想定）。
    var maintenanceResult: String? = nil
    /// Phase C-②: /me で取得した接続トークンの tier（read<edit<admin）。fail-closed で既定 .read。
    var tier: AccessTier = .read
    /// 編集可（tier≥edit）。従来の編集可フラグ相当。
    var canEdit: Bool { tier >= .edit }
    /// 削除可（tier≥admin・実ファイル/DB 削除）。
    var canDelete: Bool { tier >= .admin }
    /// /me による tier 確認が成功したか（一度だけ確認・reload 毎の再取得を避ける）。
    private var roleResolved = false

    /// Phase 4.2b-1b-2b Task 5: 共有 browse ビュー（sidebar / facet pane / detail）駆動状態。
    /// 4.2c-7: 永続化のため AppCore.RemoteSidebarSelection を参照（typealias で呼び出し側無改修）。
    typealias RemoteSidebarSelection = AppCore.RemoteSidebarSelection
    var sidebarSelection: RemoteSidebarSelection = .library
    var filterState = FilterState()
    var browserPaneState = BrowserPaneState()
    var shelves: [ShelfDTO] = []
    var detail: BookDetailDTO? = nil

    /// 表示モード（paged / infinite）。setMode 経由で変更・永続化する。
    var scrollMode: RemoteScrollMode

    /// infinite スクロールの多重 loadMore を防ぐガード。
    /// 取得中の loadMore が始まったときの `userLoadGeneration`（取得中でなければ nil）。今の値と同じ間だけ次の loadMore を断る
    /// （前の検索の続きが返らない間も、新しい一覧の続きは読める）。
    @ObservationIgnored private var loadingMoreUserGeneration: Int?

    /// G86: 1 ページ目を取りに行っている reload() の世代（いなければ nil）。それが今の世代の間は loadMore を始めない
    /// （正規表現の検索は一覧を残したまま取り直すので、続きの 2 ページ目が先に入ると page だけが進み、
    /// 後から 1 ページ目で置き換えた一覧から 2 ページ目が抜ける）。
    /// 新しい読み込みに追い越された reload は、返ってこなくても続きを止めない。
    @ObservationIgnored private var firstPageReloadGeneration: Int?

    /// G86: 上の理由で loadMore を断った印。一覧を残す取り直しの後は、画面が続きを求め直すとは限らないので、
    /// reload(clearFirst: false) が取れた後に 1 回だけ呼び直す。
    @ObservationIgnored private var refusedLoadMore = false

    /// reload()/load() のたびにインクリメントし、in-flight な loadMore を無効化するカウンタ。
    private var loadGeneration = 0
    /// G76: 利用者の操作による読み込み（reload()/load()）だけで進む世代。正規表現の reload が古くなったとき、
    /// 追い越したのがライブ同期（位置を保つ）だけなら先頭へのスクロールを求め、利用者の新しい読み込みなら
    /// 求めない（速く届いた一覧をスクロール中に、遅れた応答で先頭へ飛ばさないため）。
    private var userLoadGeneration = 0

    /// Phase 4.2c-3: 検索欄のライブフィルタ用デバウンス Task。連続入力中は最後の 1 回のみ reload。
    private var searchDebounce: Task<Void, Never>?
    /// 検索欄入力時に呼ぶ。300ms デバウンスして reload（連続入力中は最後の1回のみ）。
    func scheduleSearchReload() {
        searchDebounce?.cancel()
        searchDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            await self?.reload()
        }
    }

    /// infinite モードの 1 チャンク件数（paged の per とは独立した固定値）。
    private let infiniteChunkSize = 100

    let coverCache: RemoteCoverCache

    /// G60: 外部ビューアの設定（テストは別の suite の設定を差し込む。本番は `.shared`）。
    @ObservationIgnored var viewerSettings: ViewerSettings = .shared
    /// G60: 参照ファイルで外部ビューアへ渡す道具（テストは差し替える）。
    @ObservationIgnored var viewerHandoff: ExternalViewerHandoff = .live
    /// G60 v3: 渡した後の使用の確認（待ち）。`cancelsOnClose` は直接つなぐ形（HTTP で照会する確認）だけ true。
    /// 終わった確認は自分で外す（溜めない）。
    @ObservationIgnored private var viewerUseChecks: [UUID: (task: Task<Void, Never>, cancelsOnClose: Bool)] = [:]

    /// G60 v3: 窓・画面を閉じるとき、待っている**直接つなぐ形**の確認を取り消す（閉じた後に照会を投げない）。
    /// 中継の確認は手元の保存先を読むだけなので取り消さない（窓を閉じても、確認できたビューアの記録を失わない）。
    func cancelViewerUseChecks() {
        for (id, check) in viewerUseChecks where check.cancelsOnClose {
            check.task.cancel()
            viewerUseChecks[id] = nil
        }
    }

    /// `handoff` は、その確認（確かめ直しを含む）が走っている間だけ「確認が走っている受け渡し」に載せる（片付けた記録は、
    /// 確かめ直しが走っている受け渡しにだけ付け、終わったら外す。溜めない・最終レビュー F）。
    private func trackViewerUseCheck(_ task: Task<Void, Never>, cancelsOnClose: Bool, handoff: UUID) {
        let id = UUID()
        viewerUseChecks[id] = (task, cancelsOnClose)
        checkingViewerHandoffs.insert(handoff)
        Task { [weak self] in
            await task.value
            self?.viewerUseChecks[id] = nil
            self?.checkingViewerHandoffs.remove(handoff)
            self?.settledViewerHandoffs.remove(handoff)
        }
    }
    /// G60 テスト用: ダウンロード済みコピーの読書位置の問い合わせ（nil なら本物の `OfflineStore`）。
    @ObservationIgnored var offlineLastPageOverride: ((Int) -> Int?)?
    /// G60 テスト用: 内蔵ビューアで開く本体の代わりに呼ぶ（nil なら本物）。
    /// 「内蔵へ倒した」ことを待つ陽性の合図に使い、本物の窓・`LastReadTracker.shared` に触れない。
    @ObservationIgnored var builtInOpenOverride: ((BookListItemDTO, ManifestDTO?) -> Void)?
    /// 試験用: 開けると分かった本の窓を作る代わりに呼ぶ（nil なら本物の窓を開く）。引数は用意の済んだ電子書籍（画像の本は nil）。
    @ObservationIgnored var viewerWindowOverride: ((EPUBReaderWindowController.PreparedBook?) -> Void)?
    /// G74 最終レビュー 試験用: 巻送りの manifest の取得（`fetchSiblingManifest`）の代わりに呼ぶ（nil なら本物）。
    /// 取り消しに気づかずに遅れて成功する取得は URLSession では作れない（取り消すと要求も打ち切られる）ので、これで作る。
    @ObservationIgnored var siblingManifestFetchOverride: ((Int) async throws -> ManifestDTO)?
    /// G74 Task 2: リモートのテキスト EPUB の本体を置くキャッシュ（試験は一時フォルダのものに差し替える。
    /// 既定のままだと実利用のキャッシュに書き、上限を超えた古いものを消してしまう）。
    @ObservationIgnored var remoteEPUBCache = RemoteEPUBCache()

    /// - Parameter coverCache: 既定は実利用のディスクキャッシュ（`RemotePageCache.shared`）を使う。
    ///   **テストは必ず注入すること** — 既定のままだと
    ///   `~/Library/Application Support/StackNest/RemoteCache/` に実データを作ってしまう
    ///   （G25e の Codex レビュー指摘。`RemoteCoverCache(cache: nil, ...)` を渡せば副作用が無い）。
    /// - Parameter prefs: 表示モード・per・ブラウズ状態の保存先。アプリは `UserDefaults.standard` のものを渡す。
    ///   試験は使い捨てのもの（`.temporary()`）を渡す。渡し忘れてアプリの設定の領域に書かないよう、既定値は置かない。
    init(client: RemoteLibraryClient, serverID: UUID, libraryUUID: String, libraryName: String,
         locked: Bool, libraryToken: String? = nil, coverCache: RemoteCoverCache? = nil,
         offlineStore: OfflineStore = OfflineStore(),
         prefs: RemoteBrowsePreferences) {
        self.client = client
        self.prefs = prefs
        self.offlineStore = offlineStore
        self.serverID = serverID
        self.libraryUUID = libraryUUID
        self.libraryName = libraryName
        self.locked = locked
        self.lockIsSet = locked
        self.libraryToken = libraryToken
        self.coverCache = coverCache ?? RemoteCoverCache(serverID: serverID, libraryUUID: libraryUUID)
        self.per = prefs.perPageSize
        self.scrollMode = prefs.scrollMode
        // 4.2c-7: 保存済みブラウズ状態（ファセット/ソート/grid/フィルタ/サイドバー）を復元する。
        if let s = prefs.browseState(serverID: serverID, libraryUUID: libraryUUID) {
            self.browserPaneState = s.browserPaneState
            self.sortKey = s.sortKey
            self.ascending = s.ascending
            self.isGrid = s.isGrid
            self.filterState = s.filterState
            self.sidebarSelection = s.sidebar
            self.lastPersistedBrowseState = s   // 初回 reload での無駄書きを防ぐ
        }
        RemoteLibraryRegistry.shared.add(self)
    }

    var pageCountTotalPages: Int { remoteTotalPages(total: total, per: per) }

    // MARK: - Mode / per control

    /// 表示する列に要るフィールドを決める。増えた分は読み込んだ一覧に入っていないので、読み込んだ範囲を保って取り直す
    /// （表紙の表示から一覧へ切り替えたとき・列を足したとき）。まだ一度も読み始めていなければ、最初の読み込みが取る。
    func requestFields(_ fields: Set<String>) {
        guard fields != requestedFields else { return }
        let added = !fields.isSubset(of: requestedFields)
        requestedFields = fields
        if added, loadGeneration > 0 {
            Task { await liveReload() }
        }
    }

    /// 表示モードを切り替えて永続化し、先頭から読み直す。
    func setMode(_ m: RemoteScrollMode) {
        scrollMode = m
        prefs.scrollMode = m
        Task { await reload() }
    }

    /// paged の per を 20...500 にクランプして永続化し、先頭から読み直す。
    func setPer(_ n: Int) {
        per = clampRemotePerPage(n)
        prefs.perPageSize = per
        Task { await reload() }
    }

    // MARK: - Loading

    /// 現在の取得サイズ（infinite は固定チャンク、paged は per）。
    private var fetchSize: Int { scrollMode == .infinite ? infiniteChunkSize : per }

    /// 指定ページ・サイズで 1 チャンク取得する（load/reload/liveReload/loadMore 共通）。
    /// scope（sidebar）/ filter / browse（facet pane）を自動付与する。
    ///
    /// G76: 検索の 400（`.searchQuery`）は**ここ 1 か所**で扱い、`.searchQuery` を呼び手には投げない（赤い帯を出さない）。
    /// 文を `searchError` に入れ、最後に通った検索語で取り直す（それも失敗したら空の検索）。
    /// 検索欄が失敗した語のままの間は、その語を送らず最後に通った語で取る。
    /// 応答が返ったときに検索欄が既に変わっていれば（古い取得）、検索の状態には触らない
    /// （古い成功が今のエラーを消したり、通った語を古い語へ戻したりしないように）。
    ///
    /// 2 ページ目以降で失敗したときは、そのページだけ別の語で取って継ぎ足すと絞った一覧と絞っていない一覧が
    /// 混ざる。そこで状態だけ直して `SearchFallbackRestart` を投げ、呼び手が 1 ページ目から 1 つの語で取り直す
    /// （`restartFromFirstPage`）。
    private func fetchChunk(page: Int, size: Int) async throws -> BookPageDTO {
        let typed = query
        var q = failedSearch?.query == typed ? acceptedSearchQuery : typed
        var attempts = 0
        while true {
            do {
                let result = try await fetchBooksPage(page: page, size: size, query: q)
                if query == typed {
                    acceptedSearchQuery = q
                    if q == typed { searchError = nil }
                }
                return result
            } catch RemoteClientError.searchQuery(let code, let message) {
                attempts += 1
                // "" は正規表現ではないので失敗しないはず。万一に備え、回数で止める（presentRemoteError が受ける）。
                guard attempts < 3, !q.isEmpty else {
                    throw RemoteClientError.searchQuery(code: code, message: message)
                }
                if query == typed {
                    if q == typed {
                        failedSearch = (typed, message)
                        searchError = message
                    }
                    // 最後に通った語そのものが失敗した（時間切れなど）→ 次は空の検索。
                    if q == acceptedSearchQuery { acceptedSearchQuery = "" }
                    q = failedSearch?.query == typed ? acceptedSearchQuery : typed
                } else {
                    // 古い取得: 状態に触らず、その場で次の語を決める。
                    q = acceptedSearchQuery != q ? acceptedSearchQuery : ""
                }
                guard page == 1 else { throw SearchFallbackRestart() }
            }
        }
    }

    /// 位置を保つ取り直し（`liveReload`）を始めたときの世代と、検索欄の番号。
    private struct RefreshContext {
        let gen: Int
        let queryVersion: Int
    }

    /// 取り直しの結果をまだ使えるか。より新しい読み込みが走ったか、検索欄が変わったら使わない。検索欄が変わると
    /// 少し後に読み直すので（`scheduleSearchReload`）、その間に前の語と新しい語の一覧を混ぜない。
    private func isCurrent(_ context: RefreshContext) -> Bool {
        context.gen == loadGeneration && context.queryVersion == queryVersion
    }

    /// `fetchChunk` と同じ。混雑で断られたら、待って 1 回だけ取り直す。待つ間に取り直しが古くなったら、
    /// 結果を捨てるだけなので送り直さない（`CancellationError` を投げる。呼び手は `isCurrent` を見て黙って終わる）。
    private func fetchChunkRetryingOnceWhenBusy(page: Int, size: Int, for context: RefreshContext) async throws -> BookPageDTO {
        var isRetry = false
        return try await retryingOnceWhenBusy {
            if isRetry, !isCurrent(context) { throw CancellationError() }
            isRetry = true
            return try await fetchChunk(page: page, size: size)
        }
    }

    /// Phase C-②: 接続トークンの tier（編集/削除可否）は一度だけ確認する。取り直しは
    /// filter/sort/page 変更の度に走るため毎回 /me を叩かない。失敗時は roleResolved を
    /// 立てず次の取り直しで再試行（fail-closed: 解決するまで tier=.read）。
    private func resolveRoleIfNeeded() async {
        guard !roleResolved, let me = try? await client.me(libraryToken: libraryToken) else { return }
        tier = me.tier
        roleResolved = true
        // Minor #4: loadShelves が tier 解決前（.read）にお気に入り取得をスキップしている
        // 可能性があるため、edit 判明時に一度取得しておく（favoriteBookIDs 内で canEdit gate 済み）。
        await refreshFavoriteIDs()
    }

    /// G76: 2 ページ目以降で検索の 400 を受け、取る語が変わった合図（`fetchChunk` が投げ、呼び手が受ける）。
    private struct SearchFallbackRestart: Error {}

    /// G76: 取る語が変わったので、1 ページ目から 1 つの語で取り直す（一覧の窓は 1 チャンクに縮むので先頭へ戻す）。
    private func restartFromFirstPage(gen: Int) async {
        let context = RefreshContext(gen: gen, queryVersion: queryVersion)
        do {
            let result = try await fetchChunk(page: 1, size: fetchSize)
            guard isCurrent(context) else { return }
            page = 1
            listQueryVersion = context.queryVersion
            books = result.items
            total = result.total
            errorText = nil
            listScrollResetVersion += 1
        } catch let e as RemoteClientError {
            if case .cancelled = e { return }
            guard isCurrent(context) else { return }
            presentRemoteError(e)
        } catch {
            if Task.isCancelled { return }
            guard isCurrent(context) else { return }
            errorText = String(localized: "読み込みに失敗しました")
        }
    }

    private func fetchBooksPage(page: Int, size: Int, query: String) async throws -> BookPageDTO {
        let (scope, scopeId, recentDays) = scopeParams()
        return try await client.fetchBooks(
            libraryUUID: libraryUUID,
            query: query.isEmpty ? nil : query,
            sort: sortKey,
            ascending: ascending,
            page: page,
            per: size,
            libraryToken: libraryToken,
            scope: scope, scopeId: scopeId, recentDays: recentDays,
            filter: filterState, browse: browseConstraints(),
            fields: requestedFields
        )
    }

    // MARK: - Scope / browse params

    private func scopeParams() -> (String?, Int64?, Int?) {
        switch sidebarSelection {
        case .library: return (nil, nil, nil)
        case .favorites(let id): return ("favorites", id, nil)
        case .recent: return ("recent", nil, recentDaysSetting)
        case .shelf(let id): return ("shelf", id, nil)
        case .smartShelf(let id): return ("smartShelf", id, nil)
        }
    }

    private func browseConstraints() -> [BrowseConstraint] {
        zip(browserPaneState.fields, browserPaneState.selections).compactMap { (f, s) in
            guard let f, let s else { return nil }
            return BrowseConstraint(column: f.sqlColumn, value: s)
        }
    }

    /// paged のページ送り。現在の page を per サイズで取得し books を置換する。
    func load() async {
        loadGeneration += 1
        userLoadGeneration += 1
        listQueryVersion = queryVersion
        let gen = loadGeneration
        do {
            let result = try await fetchChunk(page: page, size: per)
            // G76: より新しい読み込みが走った（検索欄が変わった）→ 古い応答で一覧を置き換えない。
            guard gen == loadGeneration else { return }
            books = result.items
            total = result.total
            errorText = nil
        } catch is SearchFallbackRestart {
            guard gen == loadGeneration else { return }
            await restartFromFirstPage(gen: gen)
        } catch let e as RemoteClientError {
            guard gen == loadGeneration else { return }
            presentRemoteError(e)
        } catch {
            guard gen == loadGeneration else { return }
            errorText = String(localized: "読み込みに失敗しました")
        }
    }

    /// 先頭から読み直す（query/sort/ascending/mode/per 変更時）。books を置換する。
    func reload(clearFirst: Bool = true) async {
        // 一覧を残す取り直しに追い越される続きは捨てられるので、取れた後に呼び直す。
        let overtakesLoadMore = !clearFirst && loadingMoreUserGeneration == userLoadGeneration
        loadGeneration += 1
        userLoadGeneration += 1
        listQueryVersion = queryVersion
        let gen = loadGeneration
        let userGen = userLoadGeneration
        // 位置を保つ取り直しが重なったときは残す（前の取り直しが断った続きを、後の取り直しが呼び直す）。
        if clearFirst { refusedLoadMore = false }
        if overtakesLoadMore { refusedLoadMore = true }
        // clearFirst=false: 一括編集後の再取得などで、旧リストを保持したまま差し替える
        // （books=[] による一瞬の空表示＝smoke A1 インラインを防ぐ）。
        // G76: 正規表現の書き方のときは先に空にしない（打ちかけ・壊れたパターンで一覧が消えて見えないように）。
        // 取れてから差し替え、先頭へのスクロールもそのときに求める。
        let regexSearch = RegexSearchQuery.looksLikeRegex(query.trimmingCharacters(in: .whitespacesAndNewlines))
        // ページ表示はすぐ 1 へ戻す（取り直しの間に追い越すライブ同期・ページ送りが、新しい検索の 1 ページ目から数えるように）。
        // 無限スクロールは一覧を入れ替えるか空にするときに戻す（page が、残している一覧の冊数と対応しているため）。
        if scrollMode == .paged { page = 1 }
        if clearFirst && !regexSearch {
            books = []
            page = 1
            // G16 E1: ユーザー操作由来のリセットのみ先頭スクロールを要求する。
            listScrollResetVersion += 1
        }
        do {
            // G86: 続きの読み込みを止めるのは、1 ページ目を取って反映するまで（後ろの /me や本を開く処理は待たせない）。
            // 失敗・取り消しでもここを抜けるときに戻る。外側の catch までに待ちは無いので、間に loadMore は入らない。
            do {
                firstPageReloadGeneration = gen
                defer { if firstPageReloadGeneration == gen { firstPageReloadGeneration = nil } }
                // 先に一覧を空にしているので、混雑で断られたまま止まらないよう 1 回だけ取り直す。
                let result = try await retryingOnceWhenBusy { try await fetchChunk(page: 1, size: fetchSize) }
                // G76: より新しい読み込みが走った（検索欄・棚が変わった）→ 古い応答で一覧・件数を置き換えない
                // （今の検索のエラーと、最後に通った語の一覧が食い違う）。一覧は新しい読み込みが反映する。
                // tier の確認と resume 意図の消費は一覧と無関係なので、古い応答でも続ける。
                if gen == loadGeneration {
                    page = 1
                    books = result.items
                    total = result.total
                    errorText = nil
                    // 一覧を残していた間（正規表現の検索）に断った続きを、次の取り直しへ持ち越さない。
                    if clearFirst { refusedLoadMore = false }
                }
            }
            // G86: 断った続きを呼び直す（/me などを待たせない）。先頭へ戻る取り直しでは呼び直さない
            // （先に空にした表は毎回 loadMore を呼ぶので、2 ページ目を余分に取ってしまう）。
            if !clearFirst && refusedLoadMore {
                refusedLoadMore = false
                Task { await loadMore() }
            }
            // G76: 取れてから先頭へ。壊れた語で最後に通った語の一覧に戻ったときも求める
            // （page=1 から取り直して無限スクロールの窓が縮むので、位置を残すと空の末尾に取り残される・G16 E）。
            // 利用者の操作の結果なので、位置を保つ取り直し（liveReload）に追い越されたときも求める。
            // 利用者の新しい読み込み（reload/load）に追い越されたときは求めない（そちらが位置を決める）。
            if clearFirst && regexSearch && userGen == userLoadGeneration {
                listScrollResetVersion += 1
            }
            await resolveRoleIfNeeded()
            // Phase 4.2c-2: 最初の本一覧ロード成功後に resume 意図を 1 回だけ消費する。
            // self-clear するため再 reload では再発火しない。
            if let pend = pendingOpenBookID {
                pendingOpenBookID = nil
                await openBookByID(pend.id, resumeDirect: pend.resume)
            }
        } catch let e as RemoteClientError {
            // G21 #4: reload() は「キャンセル源が無い」とは言い切れない — 初回ロード
            // （RemoteBookTable.swift の `.task { await state.reload(); ...; await state.runLiveSync() }`）は
            // SwiftUI `.task` の view 消滅キャンセルに乗るし、scheduleSearchReload() の
            // `searchDebounce?.cancel()` も同じ Task 文脈で走っている reload() の in-flight fetch を
            // URLError.cancelled にしうる。どちらも「より新しい reload/画面破棄に追い越された」だけで
            // 異常ではないため、liveReload と同様に赤字にしない。
            if case .cancelled = e { return }
            // G76: 古い読み込みの失敗は、今の一覧を空にせず帯も出さない（新しい読み込みが結果を出す）。
            guard gen == loadGeneration else { return }
            // G76: 正規表現のときは先に空にしていないので、失敗したら空にする（替えた先の棚に前の棚の本を残さない）。
            if clearFirst && regexSearch {
                books = []
                page = 1
            }
            // G12b-3b Task 1: 赤バナー切り分け用（一括編集中の自エコー reload 競合を activeBatchCount で判別）。
            Self.reloadLog.warning("reload failed during activeBatchCount=\(self.activeBatchCount, privacy: .public): \(Self.logSummary(e), privacy: .public)")
            presentRemoteError(e)
        } catch {
            if Task.isCancelled { return }
            guard gen == loadGeneration else { return }
            if clearFirst && regexSearch {
                books = []
                page = 1
            }
            errorText = String(localized: "読み込みに失敗しました")
        }
        // 4.2c-7: filter/sort/facet/sidebar/mode 変更はいずれも reload を伴うため、
        // ここで現在のブラウズ状態を (serverID, libraryUUID) 単位で永続化する。
        persistBrowseState()
    }

    /// SSE ライブ同期由来の再取得（reconnect の .connected / ストリーム終了の取りこぼし回収 /
    /// .structureChanged・.bookChanged の反映）と、本の操作（編集・評価・表紙など）の後・列を足したときに使う、**ページ/スクロール位置を保持する** reload。
    /// reload() は page=1 にリセットするため、~5s HB で維持される SSE が周期的に再確立されるたび
    /// 一覧が先頭へ戻る（無限スクロールは先頭 100 に truncate・ページ表示は 1 ページ目）重大 UX バグを
    /// 起こしていた。ユーザー操作（filter/sort/sidebar/mode 変更）は従来どおり reload()（先頭リセット）。
    /// Codex review (G12b-3c): `loadMore` と同じ loadGeneration ガードで、reconnect と
    /// デバウンス済み SSE 由来の重複呼び出しが競合したときに古い fetch が新しい状態を
    /// 上書きしないようにする。books/total/page は世代が一致したときだけ代入する。
    /// ページ表示ブランチは各 await fetchChunk の直後でガードする。無限スクロールブランチは
    /// G16 B1 で並列 task group 化されたため、各 fetch 完了直後ではなく group 完了後・
    /// books/total/page への反映直前に 1 回だけガードする（詳細は下記実装コメント）。
    func liveReload() async {
        loadGeneration += 1
        let gen = loadGeneration
        let context = RefreshContext(gen: gen, queryVersion: queryVersion)
        do {
            if scrollMode == .infinite {
                // 無限スクロール: 現在ロード済みのページ数ぶんを infiniteChunkSize 単位で複数リクエスト
                // 再取得して表示窓を維持する。**1 リクエストでの一括取得は不可**（サーバが per を 1...500 に
                // clamp するため、500 件超のロード窓が 500 に truncate され ~500 件へ戻る＝重大バグ）。
                // G16 B1: 逐次 (for p in 1...pagesLoaded { await fetchChunk }) だと N ページで N 回の
                // 直列往復が発生し SSE reconnect のたびに遅延が線形に伸びていたため、withThrowingTaskGroup で
                // 並列化する。ページ番号→結果の辞書に集めてから 1...pagesLoaded の昇順で組み立てる
                // （task 完了順に依存しない）。途中の per-page ガードは行わず、group 完了後・
                // books/total/page への反映直前に 1 回だけ loadGeneration を確認する
                // （より新しい liveReload/loadMore が走っていればこの結果は丸ごと破棄）。
                let pagesLoaded = max(1, Int(ceil(Double(books.count) / Double(infiniteChunkSize))))
                let chunkSize = infiniteChunkSize
                var resultsByPage: [Int: BookPageDTO] = [:]
                // G76: 1 ページ目を先に取って検索語を決めてから（壊れた語なら最後に通った語へ）、残りをその語で並列に取る。
                // 並列のまま各ページが別々に取り直すと、絞った一覧と絞っていない一覧が混ざる。
                resultsByPage[1] = try await fetchChunkRetryingOnceWhenBusy(page: 1, size: chunkSize, for: context)
                // 古くなっていれば結果は捨てるので、残りのページを読まない。
                guard isCurrent(context) else { return }
                if pagesLoaded > 1 {
                    try await withThrowingTaskGroup(of: (Int, BookPageDTO).self) { group in
                        for p in 2...pagesLoaded {
                            group.addTask {
                                let result = try await self.fetchChunkRetryingOnceWhenBusy(page: p, size: chunkSize, for: context)
                                return (p, result)
                            }
                        }
                        for try await (p, result) in group {
                            resultsByPage[p] = result
                        }
                    }
                }
                guard isCurrent(context) else { return }   // より新しい liveReload/loadMore が走った → このフェッチは破棄
                var acc: [BookListItemDTO] = []
                for p in 1...pagesLoaded {
                    if let result = resultsByPage[p] { acc.append(contentsOf: result.items) }
                }
                // total はロード済み末尾ページ（pagesLoaded）の応答値を優先し、欠落時は取得できた
                // 応答の中の最大値にフォールバックする。
                let newTotal = resultsByPage[pagesLoaded]?.total ?? resultsByPage.values.map(\.total).max() ?? total
                // 取り直しの間に loadMore が続きを足していたら、下の入れ替えで消えるので、もう一度読む。
                let losesLoadedChunk = books.count > pagesLoaded * chunkSize
                books = acc
                listQueryVersion = context.queryVersion
                total = newTotal
                page = pagesLoaded   // loadMore の次ページ計算（page+1）を現在の窓に整合させる
                if losesLoadedChunk { Task { await loadMore() } }
            } else {
                // ページ表示: 現在ページをそのまま再取得（page を変えない）。
                var result = try await fetchChunkRetryingOnceWhenBusy(page: page, size: per, for: context)
                guard isCurrent(context) else { return }
                var finalPage = page
                // Fix (G12b-3c): 他クライアントの削除で総ページ数が縮み、現在ページが総ページ数を
                // 超えた場合、空リストのまま表示せず最終ページへ clamp して再取得する。
                if result.items.isEmpty, result.total > 0, page > 1 {
                    let lastPage = max(1, Int(ceil(Double(result.total) / Double(per))))
                    result = try await fetchChunkRetryingOnceWhenBusy(page: lastPage, size: per, for: context)
                    guard isCurrent(context) else { return }
                    finalPage = lastPage
                }
                books = result.items
                listQueryVersion = context.queryVersion
                total = result.total
                page = finalPage
            }
            errorText = nil
            await resolveRoleIfNeeded()
        } catch is CancellationError {
            return   // 古くなって送り直さなかった（または取り消された）。新しい読み込みが反映する。
        } catch is SearchFallbackRestart {
            guard isCurrent(context) else { return }
            await restartFromFirstPage(gen: gen)
        } catch let e as RemoteClientError {
            // G21 #4: この liveReload は SSE 由来のデバウンス flush から呼ばれ、後続イベントで
            // liveFlushTask?.cancel() されると in-flight fetch が URLError.cancelled になる。
            // キャンセルは「より新しい reload に追い越された」だけで異常ではないので赤字にしない
            // （現在の一覧はローカルで既に正しく、追い越した reload が続けて反映する）。
            if case .cancelled = e { return }
            // 追い越された取り直しの失敗は出さない（新しい読み込みが結果を出す）。
            guard isCurrent(context) else { return }
            presentRemoteError(e)
        } catch {
            if Task.isCancelled { return }
            guard isCurrent(context) else { return }
            errorText = String(localized: "読み込みに失敗しました")
        }
        persistBrowseState()
    }

    /// 直近に永続化したブラウズ状態。reload は検索デバウンス等で高頻度に走るため、
    /// 差分があるときだけ UserDefaults へ書いて無駄な JSON 書込みを避ける。
    @ObservationIgnored private var lastPersistedBrowseState: RemoteBrowseState?

    /// 4.2c-7: 現在のブラウズ状態を (serverID, libraryUUID) 単位で UserDefaults に保存する。
    /// query（検索文字列）は一時的なものとして保存しない。直近保存値と同一なら何もしない。
    func persistBrowseState() {
        let s = RemoteBrowseState(
            browserPaneState: browserPaneState, sortKey: sortKey, ascending: ascending,
            isGrid: isGrid, filterState: filterState, sidebar: sidebarSelection)
        guard s != lastPersistedBrowseState else { return }
        lastPersistedBrowseState = s
        prefs.setBrowseState(s, serverID: serverID, libraryUUID: libraryUUID)
    }

    /// infinite モードで末尾到達時に次チャンクを追記する。
    func loadMore() async {
        guard loadingMoreUserGeneration != userLoadGeneration,
              scrollMode == .infinite,
              queryVersion == listQueryVersion,   // 検索欄が変わった後は、読み直しを待つ
              remoteNeedsNextChunk(loadedCount: books.count, total: total)
        else { return }
        if firstPageReloadGeneration == loadGeneration {
            refusedLoadMore = true
            return
        }
        // 1 ページ目を取れずに空のままの一覧（total は前の値が残る）に、2 ページ目から足さない。1 ページ目は取り直しが読む。
        guard !books.isEmpty else { return }
        var gen = loadGeneration
        let userGen = userLoadGeneration
        loadingMoreUserGeneration = userGen
        defer { if loadingMoreUserGeneration == userGen { loadingMoreUserGeneration = nil } }
        do {
            // 位置を保つ取り直し（ライブ同期）に追い越されたら、捨てた続きを取り直す。画面は末尾から動かないと続きを
            // 求め直さないので、捨てたままにすると一覧が途中で止まる。利用者の新しい読み込みに追い越されたときは続けない。
            // 取り直すのは同期 1 回につき 1 回まで（1 回ごとに応答を待つ）。
            while true {
                gen = loadGeneration
                let nextPage = page + 1
                let result = try await fetchChunk(page: nextPage, size: infiniteChunkSize)
                // 待つ間に検索欄が変わったら、足さず、取り直しもしない（この後の読み直しが 1 ページ目から読む）。
                guard queryVersion == listQueryVersion else { return }
                // 世代が同じでも、先に始まっていた取り直しが反映されて page が戻っていれば足さない（間のページが抜ける）。
                if gen == loadGeneration, nextPage == page + 1 {
                    page = nextPage
                    books.append(contentsOf: result.items)
                    total = result.total
                    errorText = nil
                    return
                }
                guard userGen == userLoadGeneration,
                      remoteNeedsNextChunk(loadedCount: books.count, total: total) else { return }
            }
        } catch is SearchFallbackRestart {
            guard gen == loadGeneration, queryVersion == listQueryVersion else { return }
            await restartFromFirstPage(gen: gen)
        } catch let e as RemoteClientError {
            guard queryVersion == listQueryVersion else { return }   // 検索欄が変わった。読み直しが結果を出す
            presentRemoteError(e)
        } catch {
            guard queryVersion == listQueryVersion else { return }
            errorText = String(localized: "読み込みに失敗しました")
        }
    }

    /// 表ヘッダのクリックでソートを適用する。同じ列の再クリックで昇降反転。
    /// 列→サーバキーは AppCore の serverSortKey 写像を使う。
    func applyHeaderSort(column: BookColumn) async {
        let key = column.serverSortKey
        if sortKey == key { ascending.toggle() } else { sortKey = key; ascending = true }
        await reload()
    }

    /// G25d: リモート呼び出しのエラーを一括処理する。**施錠ゲートの 403 はここで失効として拾う。**
    /// 経路ごとに手当てを足すと必ず漏れるため（本フェーズで何度も踏んだ構造）、
    /// エラー文言を出す入口を 1 つにして、そこで失効判定も行う。
    func presentRemoteError(_ e: RemoteClientError) {
        // G76: 検索の 400 は赤い帯にしない（通常は fetchChunk が扱い、ここには来ない）。
        if case .searchQuery(_, let message) = e {
            searchError = message
            return
        }
        if case .libraryLocked = e {
            invalidateLibraryToken()
            return
        }
        errorText = Self.message(for: e)
    }

    /// G25d: 施錠ゲートの 403 を受けた＝**保持しているライブラリトークンが失効した**
    /// （パスワード変更・施錠解除・TTL 切れ）。トークンを捨てて解錠フォームを出し直す。
    /// 鍵を持たない窓でも（別の場所で施錠された）、解錠フォームにする。
    ///
    /// `RemoteLibraryView.isUnlockFormShown` は `locked && libraryToken == nil` で判定するため、
    /// 失効した文字列を持ち続けるとフォームが出ず、利用者は拒否されたまま再認証できない
    /// （窓を閉じて開き直すしかない）。**捨てることが復帰導線になる。**
    func invalidateLibraryToken() {
        // この窓で施錠を設定している間は、鍵を受け取るまで断られて当然なので、終わってから決める（`setLibraryLock`）。
        if isSettingLock {
            lockSeenWhileSettingLock = true
            return
        }
        // 施錠の 403 が来たなら書庫は施錠されている。鍵を持たずに開いた窓（別の場所で施錠された）でも付け替える。
        lockIsSet = true
        forgetFacetValues()
        forgetStampDefinitions()
        // 解錠フォームが既に出ている間に遅れて届いた 403 では、出ている文（「パスワードが違います」など）を替えない。
        guard !isLockedOut else { return }
        errorText = libraryToken == nil ? Self.lockedWithoutKeyMessage : Self.message(for: .libraryLocked)
        libraryToken = nil
        locked = true
    }

    /// この窓で施錠を設定している途中か（設定の要求から、鍵を受け取るまで）と、その間に施錠が分かったか。
    @ObservationIgnored private var isSettingLock = false
    @ObservationIgnored private var lockSeenWhileSettingLock = false

    /// 解錠フォームを出す状態か（`RemoteLibraryView.isUnlockFormShown` と同じ式）。
    private var isLockedOut: Bool { locked && libraryToken == nil }

    /// 鍵を持たずに開いた窓で、後から施錠されたときの文（鍵のある窓は `message(for: .libraryLocked)`）。
    static var lockedWithoutKeyMessage: String {
        String(localized: "このライブラリは施錠されました。解錠してください。")
    }

    /// 解錠フォームが出ている間、書庫の一覧で施錠が外れたかを `interval` ごとに見る。外れたら一覧の画面へ戻す。
    /// 取れないとき・施錠が続いている間は何も変えない。フォームの `.task` から呼び、フォームが消えれば取り消しで終わる。
    /// 一覧・棚・ライブ同期は、出てくる一覧の側の `.task` が始めるので、ここでは取らない。
    func watchForUnlock(every interval: Duration = .seconds(10)) async {
        while isLockedOut {
            do { try await Task.sleep(for: interval) } catch { return }
            let entry = try? await client.listLibraries().first { $0.id == libraryUUID }
            // 待つ間に解錠できた・フォームが消えたなら、遅れて届いた答えは使わない。
            guard !Task.isCancelled, isLockedOut else { return }
            guard let entry, !entry.locked else { continue }
            lockIsSet = false
            locked = false
            errorText = nil
        }
    }

    func unlock(password: String) async {
        do {
            let token = try await client.unlock(libraryUUID: libraryUUID, password: password)
            libraryToken = token
            // 待つ間に `watchForUnlock` が一覧へ戻していても、鍵が出たなら書庫は施錠されている。
            locked = true
            lockIsSet = true
            errorText = nil
            await reload()
        } catch {
            // 待つ間に解錠フォームが消えていたら（施錠が外れたなど）、解錠の失敗の文を一覧に出さない。
            guard isLockedOut else { return }
            switch error as? RemoteClientError {
            case .wrongPassword?: errorText = String(localized: "パスワードが違います")
            case .forbidden?: errorText = String(localized: "解錠できませんでした。パスワードか、接続先の設定を確かめてください")
            case .server(429)?: errorText = Self.passwordAttemptsLimitedMessage
            case let e?: presentRemoteError(e)
            case nil: errorText = String(localized: "解錠に失敗しました")
            }
        }
    }

    // MARK: - Offline download (Phase 4.2b-2 Task 4)

    /// 指定本がオフライン保存済みか。
    func isDownloaded(_ bookID: Int) -> Bool {
        offlineStore.isDownloaded(serverID: serverID, libraryUUID: libraryUUID, bookID: bookID)
    }

    /// 現在ダウンロード中の本と進捗（0...1）。DL 列リング/バッチが参照。完了で nil。
    var downloadProgress: (bookID: Int, fraction: Double)? = nil

    /// 本の detail + ファイル本体 + 表紙を取得し OfflineStore に保存する。
    /// cancelToken: 一括 DL の即時キャンセル用（×ボタン）。受信中に立つと CancellationError で中断。
    func downloadBook(_ item: BookListItemDTO, cancelToken: CancelFlag? = nil) async {
        downloadProgress = (item.id, 0)
        defer { downloadProgress = nil }
        do {
            let detail = try await client.bookDetail(libraryUUID: libraryUUID, bookID: item.id, libraryToken: libraryToken)
            // G23 (M2): 本文は一時ファイルへストリーミングされる（メモリに全量を載せない）。
            let fileURL = try await client.bookFile(
                libraryUUID: libraryUUID, bookID: item.id, libraryToken: libraryToken,
                onProgress: { [weak self] f in
                    Task { @MainActor in self?.downloadProgress = (item.id, f) }
                },
                shouldCancel: { cancelToken?.isCancelled ?? false })
            // save が成功すれば move 済みで残らないが、途中で失敗した場合の後始末も担保する。
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let coverData = try? await client.coverData(libraryUUID: libraryUUID, bookID: item.id, maxw: 600, libraryToken: libraryToken)
            let ext = offlineFileExtension(for: detail, fileAt: fileURL)
            try offlineStore.save(detail, serverID: serverID, libraryUUID: libraryUUID, libraryName: libraryName,
                                  fileExtension: ext, fileURL: fileURL, coverData: coverData)
            downloadedVersion &+= 1   // UI バッジ再評価のトリガ
            errorText = nil
        } catch {
            // 4.2c-3 (D2a): ×ボタンによる中断はエラー扱いしない（要約に「中断」を出す）。
            if (cancelToken?.isCancelled ?? false) || Cancellation.isCancellation(error) || Task.isCancelled { return }
            switch error as? RemoteClientError {
            case .offline: errorText = String(localized: "ダウンロードできません（サーバに接続できません）")
            case .timeout: errorText = String(localized: "ダウンロードがタイムアウトしました")
            case .notFound, .server: errorText = String(localized: "この本はオフラインに保存できません（フォルダ型など非対応の可能性）")
            default: errorText = String(localized: "ダウンロードに失敗しました")
            }
        }
    }

    // MARK: - Multi-select (4.2b-5 → 4.2c-3: native ⌘/Shift multi-select)
    var multiSelection: Set<Int> = []
    /// 一括 DL の進捗（done, total）。実行中のみ非 nil。
    var batchProgress: (done: Int, total: Int)? = nil
    /// 一括 DL の完了要約（「○件ダウンロード」等）。4 秒後に自動で消える（A4 修正：
    /// errorText に出すと赤バナーが残り続けるため専用の自動消滅フィールドにする）。
    var batchSummary: String? = nil
    /// 4.2c-3: 要約の種別（アイコン/色の出し分け）。成功のみ=✓ / 失敗あり=⚠ / 中断=✕ / 情報=ⓘ。
    enum BatchSummaryKind { case success, warning, cancelled, info }
    var batchSummaryKind: BatchSummaryKind = .success
    private var batchSummaryToken = 0
    /// 4.2c-3 (D2a v3): スレッド安全なキャンセルトークン。bookFile のバイトループは MainActor 外で
    /// 回るため、Task.isCancelled には依存せず（v4 で不伝播のデグレ）、ロック付きフラグで
    /// ループ制御と in-flight 受信打ち切りの両方を確実に行う。
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func cancel() { lock.lock(); value = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }
    /// 実行中の一括 DL のキャンセルトークン（×ボタンが立てる）。
    private var batchCancel: CancelFlag?
    /// 一括 DL の Task ハンドル（ボタンから async を起動するため保持。cancel は補助）。
    private var batchTask: Task<Void, Never>?

    /// 要約をセットし、4 秒後に自動でクリアする（最新の要約のみ残す）。
    private func showBatchSummary(_ text: String, kind: BatchSummaryKind = .success) {
        batchSummary = text
        batchSummaryKind = kind
        batchSummaryToken &+= 1
        let token = batchSummaryToken
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self, self.batchSummaryToken == token else { return }
            self.batchSummary = nil
        }
    }

    /// 選択集合を順に DL。既 DL はスキップ、失敗しても続行、完了時に自動消滅する要約を出す。
    func downloadSelected() async { await downloadBooks(ids: multiSelection) }

    /// 指定 ID 群を順に DL する中核（単一/複数で共有）。進捗バー・×中断・要約を出す。
    private func downloadBooks(ids: Set<Int>) async {
        // isDownloaded(_:) は self.serverID / self.libraryUUID を内部で参照するため
        // BatchDownloadPlan.pending の isDownloaded クロージャはラベルなし bookID のみ渡す。
        let pending = BatchDownloadPlan.pending(selected: ids) { id in
            isDownloaded(id)
        }
        let skipped = ids.count - pending.count
        guard !pending.isEmpty else {
            showBatchSummary(skipped > 0 ? String(localized: "選択はすべてダウンロード済みです") : String(localized: "remote.batch.noBooksSelected", defaultValue: "書籍が選択されていません"),
                             kind: .info)
            return
        }
        errorText = nil   // 直前のエラーバナーをクリア（バッチ中の per-book 失敗は要約に集約）
        // 保険: 通常は startBatchDownload() が事前に作成するが、万一未作成なら×が効くよう自己生成する。
        if batchCancel == nil { batchCancel = CancelFlag() }
        let token = batchCancel
        var ok = 0, fail = 0, cancelled = false
        batchProgress = (0, pending.count)
        for (i, id) in pending.enumerated() {
            if token?.isCancelled == true { cancelled = true; break }   // D2a: ×ボタン（反復前の中断）
            guard let item = books.first(where: { $0.id == id }) else { fail += 1; continue }
            let before = downloadedVersion
            await downloadBook(item, cancelToken: token)
            if token?.isCancelled == true { cancelled = true; break }   // D2a: in-flight をキャンセルした場合
            if downloadedVersion != before { ok += 1 } else { fail += 1 }
            batchProgress = (i + 1, pending.count)
        }
        batchProgress = nil
        var parts = [String(localized: "\(ok) 件ダウンロード")]
        if skipped > 0 { parts.append(String(localized: "\(skipped) 件スキップ")) }
        if fail > 0 { parts.append(String(localized: "\(fail) 件失敗")) }
        if cancelled {
            // 中断で未完了になった件数（= 未DL対象 − 成功 − 失敗。in-flight 中断＋未着手を含む）。
            let cancelledCount = max(0, pending.count - ok - fail)
            parts.append(cancelledCount > 0 ? String(localized: "\(cancelledCount) 件中断") : String(localized: "中断"))
        }
        // per-book 失敗で downloadBook が errorText を立てている場合があるためクリアし、要約に一本化。
        errorText = nil
        // アイコン/色の出し分け: 中断 > 失敗あり > 成功のみ の優先で種別を決める。
        let kind: BatchSummaryKind = cancelled ? .cancelled : (fail > 0 ? .warning : .success)
        showBatchSummary(parts.joined(separator: " / "), kind: kind)
        downloadedVersion &+= 1
    }

    /// 4.2c-3 (D2a v3): 一括 DL を開始する。新しいキャンセルトークンを作り Task で走らせる。
    func startBatchDownload() {
        batchCancel?.cancel()
        batchTask?.cancel()
        batchCancel = CancelFlag()
        batchTask = Task { [weak self] in await self?.downloadSelected() }
    }

    /// 4.2c-4: 単一 DL も一括と同じ進捗バー/×中断 UI を出す（右クリック「ダウンロード」用）。
    func startSingleDownload(_ book: BookListItemDTO) {
        batchCancel?.cancel()
        batchTask?.cancel()
        batchCancel = CancelFlag()
        let id = book.id
        batchTask = Task { [weak self] in await self?.downloadBooks(ids: [id]) }
    }

    /// 4.2c-3 (D2a v3): 実行中の一括 DL を即時中断する。トークンを同期で立て、bookFile の
    /// バイト受信ループが次の確認点（~64KB ごと）で打ち切る。Task.cancel は補助。
    func cancelBatchDownload() {
        batchCancel?.cancel()
        batchTask?.cancel()
    }

    /// オフライン保存を削除する。
    func removeDownload(_ bookID: Int) {
        offlineStore.remove(serverID: serverID, libraryUUID: libraryUUID, bookID: bookID)
        downloadedVersion &+= 1
    }

    /// 表紙バイト列を取得する（LRU キャッシュ経由）。失敗時は nil。
    func cover(bookID: Int) async -> Data? {
        // actor 境界を越える fetch クロージャが MainActor 隔離の self を捕捉しないよう、
        // 必要な値（Sendable）をローカルにコピーしてから渡す。
        let client = self.client
        let uuid = self.libraryUUID
        let token = self.libraryToken
        let version = coverVersionByID[bookID]   // G4c: 版鍵
        do {
            return try await coverCache.data(
                for: .init(libraryUUID: uuid, bookID: bookID, maxWidth: 300, version: version)
            ) {
                try await client.coverData(
                    libraryUUID: uuid, bookID: bookID, maxw: 300, libraryToken: token)
            }
        } catch {
            return nil
        }
    }

    // MARK: - Shelves / sidebar / detail (Phase 4.2b-1b-2b Task 5)

    /// 始めた `loadShelves` の番号と、結果を `shelves` に入れた最も新しい番号。
    @ObservationIgnored private var shelvesRequested = 0
    @ObservationIgnored private var shelvesApplied = 0

    /// 棚の一覧を取り直す。混雑なら 1 回だけ取り直し、それでも取れない・通信などの一時の失敗では、
    /// 今の棚・選択・お気に入りの集合を残す。書庫を見る資格を失ったときは棚とお気に入りの集合だけを空にし、
    /// 選択は変えない（変えるとブラウズの状態として保存され、解錠した後に元の棚へ戻れない）。
    /// より新しい取得が先に結果を入れていたら、こちらの結果は捨てる。
    func loadShelves() async {
        shelvesRequested += 1
        let number = shelvesRequested
        let fetched: [ShelfDTO]?   // nil は、書庫を見る資格を失った
        do {
            fetched = try await retryingOnceWhenBusy {
                guard number > shelvesApplied else { throw CancellationError() }
                return try await client.listShelves(libraryUUID: libraryUUID, libraryToken: libraryToken)
            }
        } catch {
            if Cancellation.isCancellation(error) || Task.isCancelled { return }
            guard Self.lostLibraryAccess(error) else {
                await refreshCounts()
                return
            }
            fetched = nil
        }
        guard number > shelvesApplied, !Task.isCancelled else { return }
        shelvesApplied = number
        guard let fetched else {
            shelves = []
            favoriteBookIDs = []
            return
        }
        shelves = fetched
        // 4.2c-7: 復元した sidebar が現存しないシェルフを指す場合は library に戻す。
        // loadShelves と reload は NavigationSplitView の兄弟 task で順序保証が無く、reload が
        // 削除済みシェルフ scope で空一覧を取得した後に loadShelves が走ると「library 選択なのに
        // 0 件」が残る。値を戻したときは reload し直して正しい一覧を表示する。
        switch sidebarSelection {
        case .shelf(let id), .smartShelf(let id):
            if !shelves.contains(where: { $0.id == id }) {
                sidebarSelection = .library
                await reload()
            }
        default:
            break
        }
        await refreshCounts()
        await refreshFavoriteIDs()
    }

    /// 書庫を見る資格を失った失敗か（施錠・鍵の失効・権限なし・書庫が閉じた）。混雑や通信の失敗は含まない。
    private static func lostLibraryAccess(_ error: any Error) -> Bool {
        switch error as? RemoteClientError {
        case .libraryLocked, .unauthorized, .forbidden, .forbiddenWithReason, .notFound: return true
        default: return false
        }
    }

    /// G14: サイドバー用の安定件数（scope 非依存のライブラリ総数＋最近件数）を取得する。
    func refreshCounts() async {
        guard let c = try? await client.fetchCounts(libraryUUID: libraryUUID, libraryToken: libraryToken) else { return }
        libraryTotal = c.libraryTotal
        recentCount = c.recentCount
        recentDaysSetting = c.recentDays
    }

    func setSidebar(_ s: RemoteSidebarSelection) {
        guard s != sidebarSelection else { return }
        sidebarSelection = s
        Task { await reload() }
    }

    /// 詳細ペインの絞り込みジャンプ（作者等の「→」）。ローカル同様、DetailField を BrowseField に
    /// 写像できれば filterState に反映、できなければ検索にフォールバックして reload する（自由記載バグ修正）。
    func jumpToFilter(field: DetailField, value: String) async {
        if let bf = BrowserPaneState.BrowseField(from: field) {
            filterState.replaceSelection(for: bf.rawValue, with: [value])
        } else {
            // G76（spec §4.7）: `/`・`http://` で始まる題名・メモは、その値に当たる正規表現に直してから入れる（手元と同じ）。
            query = AppState.searchText(forJumpTo: field, value: value)
        }
        await reload()
    }

    /// 一覧の画面が出たとき（窓を開いたとき・解錠のフォームから戻ったとき）に一覧を取る。
    /// 本を選んだままなら、その詳細も取り直す（施錠の間に断られて空になっていても、一覧の選択は変わらないので、
    /// 同じ本を押しても取り直されない）。
    func loadForBrowsing() async {
        await reload()
        guard !isLockedOut, let id = selection else { return }
        await selectBook(id)
    }

    /// 最後に手元で既読にした本と日時（`selectBook` が取得中に開いた本の、古い詳細を見分ける）。
    @ObservationIgnored private var lastOpenedMark: (id: Int, at: Date)?

    /// 開いた本を手元で既読にする。一覧の行と、詳細に出ている本なら詳細も同じ日時にそろえる
    /// （サーバは既読の変化を知らせないので、ここで直さないと詳細だけ選び直すまで古いまま残る）。
    private func markOpenedBookRead(_ id: Int) {
        let now = Date()
        lastOpenedMark = (id, now)
        books = books.markingRead(bookID: id, at: now)
        if let shown = detail, shown.id == id { detail = shown.markingRead(at: now) }
    }

    func selectBook(_ id: Int?) async {
        selection = id
        guard let id else { detail = nil; return }
        // 取得が終わるまでは前の詳細を出しておく（選び替えのたびに詳細が空になるちらつきを避ける）。
        // 待つ間に別の本が選ばれていたら、結果は捨てる。
        let startedAt = Date()
        do {
            let fetched = try await client.bookDetail(libraryUUID: libraryUUID, bookID: id, libraryToken: libraryToken)
            guard selection == id else { return }
            // 取りに行っている間に開いた本なら、届いた詳細は開く前のことがあるので、開いた日時を入れ直す。
            if let mark = lastOpenedMark, mark.id == id, mark.at >= startedAt {
                detail = fetched.markingRead(at: mark.at)
            } else {
                detail = fetched
            }
        } catch {
            guard selection == id else { return }
            // 一時的な失敗・取り消しでは、選んだ本の詳細なら残す。ほかの失敗（本が無い・施錠・権限なしなど）では空にする。
            if Self.isTransientFailure(error), detail?.id == id { return }
            detail = nil
        }
    }

    /// Phase 4.2b-3 Task 4: BookPatch をサーバへ PATCH し、詳細・一覧を更新する。
    /// BookPatch → BookPatchDTO 変換（単一/一括編集で共有）。
    static func patchToDTO(_ patch: BookPatch) -> BookPatchDTO {
        let dirStr: (PageDirection) -> String = { dir in
            switch dir {
            case .rightToLeft: return "rtl"
            case .leftToRight: return "ltr"
            }
        }
        return BookPatchDTO(
            title: patch.title, author: patch.author, genre: patch.genre,
            neta: patch.neta, memo: patch.memo,
            keywordA: patch.keywordA, keywordB: patch.keywordB, keywordC: patch.keywordC,
            rating: patch.rating, unseen: patch.unseen,
            series: patch.series, volume: patch.volume, bookType: patch.bookType,
            pageDirection: patch.pageDirection.map { dirStr($0) },
            clearSeries: patch.clearSeries, clearVolume: patch.clearVolume,
            clearPageDirection: patch.clearPageDirection)
    }

    func applyRemotePatch(bookID: Int, patch: BookPatch) async {
        let dto = Self.patchToDTO(patch)
        // G16 A2: 逆 patch は PATCH 応答の previous（サーバ pre-image）から作る。旧サーバ
        // （previous 非対応）向けにのみ、呼び出し前のキャッシュ値をフォールバックとして保持する。
        let cacheOld = books.first(where: { $0.id == bookID })
        do {
            let detail = try await client.updateBook(libraryUUID: libraryUUID, bookID: bookID, patch: dto, libraryToken: libraryToken)
            let inversePatch: BookPatchDTO?
            if let previous = detail.previous {
                inversePatch = Self.inversePatch(applied: dto, previous: previous)
            } else {
                inversePatch = cacheOld.map { Self.inversePatch(applied: dto, old: $0) }
            }
            // PATCH 成功時のみ undo に積む（失敗した編集は undo 対象にしない）。
            if let inversePatch { pushUndo(.rePatch([(bookID: bookID, patch: inversePatch)])) }
            await selectBook(bookID)   // 詳細ペインを最新内容で再描画
            await liveReload()         // 一覧行も位置保持で更新
        } catch {
            if case RemoteClientError.forbidden = error { errorText = String(localized: "編集権限がありません") }
            else { errorText = Self.limitMessage(for: error) ?? String(localized: "編集に失敗しました") }
        }
    }

    // MARK: - G12b-3c S5: リモート undo/redo（メタ編集の逆 patch・削除の restore）

    /// メタ編集(rePatch)・削除(restore)の undo 単位。
    enum RemoteUndoOp {
        case rePatch([(bookID: Int, patch: BookPatchDTO)])   // メタ編集の逆
        case restore([BookRestoreDTO])                        // 削除の逆
    }
    @ObservationIgnored private var undoStack: [RemoteUndoOp] = []
    @ObservationIgnored private var redoStack: [RemoteUndoOp] = []
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    /// メニューの有効/無効判定用の変更カウンタ（push/pop のたびに ++。Observation 対象）。
    var undoStateVersion = 0
    private func pushUndo(_ op: RemoteUndoOp) {
        undoStack.append(op)
        redoStack.removeAll()
        undoStateVersion += 1
    }

    /// G16 A2: 適用済み patch (`applied`) と PATCH 応答の pre-image (`previous`) から逆 patch を作る。
    /// 変更対象フィールドの正は `applied`（＝このクライアントが実際に送った outgoing patch）であり、
    /// `previous` の側では判別できない: BookPatchDTO は Optional フィールドを encodeIfPresent で
    /// 符号化するため、「旧値が真に nil」だったフィールドは previous の JSON からも省略され、
    /// decode 後は「そもそも previous に含まれていない」場合と区別が付かない。そのため、
    /// 必ず applied 側のフィールドでループし、その旧値だけを previous から読む。
    /// clearSeries/clearVolume/clearPageDirection で NULL 化した場合も previous の旧値（nil で
    /// なければ）を使って復元方向を決める。previous はサーバの pre-image なので、cache（books 配列）
    /// が他クライアントの並行編集で古くなっていても正しい逆 patch を作れる。
    static func inversePatch(applied: BookPatchDTO, previous: BookPatchDTO) -> BookPatchDTO {
        var inv = BookPatchDTO()
        if applied.title != nil { inv.title = previous.title }
        // タグ系 optional 文字列は clear-flag が無いため、旧値が真に nil のときは "" で復元する
        // （nil のままだと「変更なし」扱いで入力値が残る＝空欄→値入力の ⌘Z が効かない。編集シートの
        // 空クリアも "" を保存するので "" 復元は整合的。2026-07-17 smoke 指摘）。
        if applied.author != nil { inv.author = previous.author ?? "" }
        if applied.genre != nil { inv.genre = previous.genre ?? "" }
        if applied.neta != nil { inv.neta = previous.neta ?? "" }
        if applied.memo != nil { inv.memo = previous.memo ?? "" }
        if applied.keywordA != nil { inv.keywordA = previous.keywordA ?? "" }
        if applied.keywordB != nil { inv.keywordB = previous.keywordB ?? "" }
        if applied.keywordC != nil { inv.keywordC = previous.keywordC ?? "" }
        if applied.rating != nil { inv.rating = previous.rating }
        if applied.unseen != nil { inv.unseen = previous.unseen }
        if applied.bookType != nil { inv.bookType = previous.bookType }
        if applied.series != nil || applied.clearSeries {
            if let s = previous.series { inv.series = s } else { inv.clearSeries = true }
        }
        if applied.volume != nil || applied.clearVolume {
            if let v = previous.volume { inv.volume = v } else { inv.clearVolume = true }
        }
        if applied.pageDirection != nil || applied.clearPageDirection {
            if let pd = previous.pageDirection { inv.pageDirection = pd } else { inv.clearPageDirection = true }
        }
        return inv
    }

    /// フォールバック専用（旧サーバ: PATCH 応答に previous が無い場合のみ使用）。
    /// 適用済み patch (`applied`) と適用前の本の状態 (`old`) から逆 patch を作る。
    /// `old` は一覧表示用 BookListItemDTO なので、そこに存在しないフィールド（pageDirection）や、
    /// clear 手段のない optional フィールド（author/genre/neta/memo/keywordA-C を NULL に戻す方法が
    /// BookPatchDTO に無い）で旧値が nil の場合は、その項目を逆 patch に含めない
    /// （＝「表示済みフィールドの復元」。Task 8 brief 参照。捕捉できない項目は undo で復元されない）。
    /// また cache 由来のため、他クライアントの並行編集で古くなっている可能性がある
    /// （previous が使える新サーバでは常にそちらを優先する＝G16 A2）。
    static func inversePatch(applied: BookPatchDTO, old: BookListItemDTO) -> BookPatchDTO {
        var inv = BookPatchDTO()
        if applied.title != nil { inv.title = old.title }
        // タグ系 optional 文字列は clear-flag が無いため旧値 nil は "" で復元（previous 版と同旨）。
        if applied.author != nil { inv.author = old.author ?? "" }
        if applied.genre != nil { inv.genre = old.genre ?? "" }
        if applied.neta != nil { inv.neta = old.neta ?? "" }
        if applied.memo != nil { inv.memo = old.memo ?? "" }
        if applied.keywordA != nil { inv.keywordA = old.keywordA ?? "" }
        if applied.keywordB != nil { inv.keywordB = old.keywordB ?? "" }
        if applied.keywordC != nil { inv.keywordC = old.keywordC ?? "" }
        if applied.rating != nil { inv.rating = old.rating }
        if applied.unseen != nil { inv.unseen = old.unseen }
        if applied.bookType != nil { inv.bookType = old.bookType }
        if applied.series != nil || applied.clearSeries {
            if let s = old.series { inv.series = s } else { inv.clearSeries = true }
        }
        if applied.volume != nil || applied.clearVolume {
            if let v = old.volume { inv.volume = v } else { inv.clearVolume = true }
        }
        // pageDirection/clearPageDirection: BookListItemDTO に旧値がないため意図的に反転しない。
        return inv
    }

    /// 直近の undo 単位を取り消す（rePatch=逆 patch を再適用 / restore=削除を復元）。
    /// 成功後は reload して一覧を最新化し、選択中の詳細も再取得する。
    ///
    /// Codex review (G12b-3c): 失敗（オフライン等）した回だけ opposite stack（redo）へ積むと、
    /// サーバ側は何も変わっていないのに次の redo/undo が実体のない操作を適用してしまう。
    /// ルール: バッチ内で 1 件でも成功したら「このバッチは成功」とみなし、成功した項目だけ
    /// opposite stack に積む（部分成功は許容）。1 件も成功しなかった場合は「開始できなかった」
    /// とみなし、pop した op をそのまま元の stack へ戻して再試行可能にし、opposite stack には
    /// 積まず、reload/選択更新もせずに return する。
    func undo() async {
        guard let op = undoStack.popLast() else { return }
        undoStateVersion += 1
        switch op {
        case .rePatch(let items):
            var redoItems: [(bookID: Int, patch: BookPatchDTO)] = []
            var anySucceeded = false
            var refusal: String?
            for (id, inv) in items {
                // G16 A2: フォールバック用に呼び出し前のキャッシュ値も保持しておく（旧サーバのみ使用）。
                let cacheOld = books.first(where: { $0.id == id })
                do {
                    let detail = try await client.updateBook(libraryUUID: libraryUUID, bookID: id, patch: inv, libraryToken: libraryToken)
                    anySucceeded = true
                    let redoPatch: BookPatchDTO?
                    if let previous = detail.previous {
                        redoPatch = Self.inversePatch(applied: inv, previous: previous)
                    } else {
                        redoPatch = cacheOld.map { Self.inversePatch(applied: inv, old: $0) }
                    }
                    if let redoPatch { redoItems.append((id, redoPatch)) }
                } catch {
                    // この本の取り消しは失敗。redo 対象に含めず、他の本の取り消しは続行する。
                    refusal = refusal ?? Self.limitMessage(for: error)
                }
            }
            guard anySucceeded else {
                undoStack.append(op)
                errorText = refusal ?? String(localized: "取り消しに失敗しました")
                return
            }
            redoStack.append(.rePatch(redoItems))
        case .restore(let rows):
            let result: RestoreResultDTO
            do {
                result = try await client.restoreBooks(rows, libraryUUID: libraryUUID, libraryToken: libraryToken)
            } catch {
                undoStack.append(op)
                errorText = String(localized: "取り消しに失敗しました")
                return
            }
            // G16 A1: 0 件復元は「サーバは受理したが対象が見つからなかった（＝実質失敗）」。
            // 元の undoStack には戻さない（再試行しても結果は変わらない見込みのため）、かつ
            // redo スタックにも積まない（何も戻っていないのに「やり直し」を提示しない）。
            guard result.restored > 0 else {
                errorText = String(localized: "取り消せませんでした（対象が見つかりません）")
                return
            }
            // G16 Codex Critical: 部分復元（id 衝突で一部スキップ／path 検証で一部見送り）のとき、
            // redo に元の rows を全部積むと、redo（再削除）が「実際には復元されなかった id」まで
            // delete してしまい、衝突でその id を占有していた別の本を誤って消す。サーバーが
            // 返した restoredIDs（実際に復元できた id）で絞り込み、復元できた行だけを redo に積む。
            let restoredRows = rows.filter { result.restoredIDs.contains($0.id) }
            if !restoredRows.isEmpty { redoStack.append(.restore(restoredRows)) }
        }
        await liveReload()
        if let id = selection { await selectBook(id) }
    }

    /// 直近に undo した操作をやり直す（成功/失敗の扱いは undo() と同一ルール。上記コメント参照）。
    func redo() async {
        guard let op = redoStack.popLast() else { return }
        undoStateVersion += 1
        switch op {
        case .rePatch(let items):
            var undoItems: [(bookID: Int, patch: BookPatchDTO)] = []
            var anySucceeded = false
            var refusal: String?
            for (id, p) in items {
                // G16 A2: フォールバック用に呼び出し前のキャッシュ値も保持しておく（旧サーバのみ使用）。
                let cacheOld = books.first(where: { $0.id == id })
                do {
                    let detail = try await client.updateBook(libraryUUID: libraryUUID, bookID: id, patch: p, libraryToken: libraryToken)
                    anySucceeded = true
                    let undoPatch: BookPatchDTO?
                    if let previous = detail.previous {
                        undoPatch = Self.inversePatch(applied: p, previous: previous)
                    } else {
                        undoPatch = cacheOld.map { Self.inversePatch(applied: p, old: $0) }
                    }
                    if let undoPatch { undoItems.append((id, undoPatch)) }
                } catch {
                    // この本のやり直しは失敗。undo 対象に含めず、他の本のやり直しは続行する。
                    refusal = refusal ?? Self.limitMessage(for: error)
                }
            }
            guard anySucceeded else {
                redoStack.append(op)
                errorText = refusal ?? String(localized: "やり直しに失敗しました")
                return
            }
            undoStack.append(.rePatch(undoItems))
        case .restore(let rows):
            // restore の redo = 再削除。DB-only（trash:false）で行う: 元が trash 削除でも、
            // ファイルは undo（restore）時点で既にゴミ箱から復元済みのため、ここで trash:true にすると
            // 実ファイルの扱いが往復のたびに増える／不整合になりうる。DB のみ削除して往復を安全にする。
            var reRows: [BookRestoreDTO] = []
            var anySucceeded = false
            for r in rows {
                do {
                    _ = try await client.deleteBook(libraryUUID: libraryUUID, bookID: r.id, trash: false, libraryToken: libraryToken)
                    anySucceeded = true
                    reRows.append(r)
                } catch {
                    // この本の再削除は失敗。undo 対象に含めず、他の本は続行する。
                }
            }
            guard anySucceeded else {
                redoStack.append(op)
                errorText = String(localized: "やり直しに失敗しました")
                return
            }
            undoStack.append(.restore(reRows))
        }
        await liveReload()
    }

    // MARK: - 4.2c-6a: 一括メタ編集（replace・per-book PATCH＋進捗/中断）

    /// 詳細ペイン複数選択編集の進捗（done, total）。実行中のみ非 nil。
    var editProgress: (done: Int, total: Int)? = nil
    var editSummary: String? = nil
    var editSummaryKind: BatchSummaryKind = .success
    private var editSummaryToken = 0
    private var editCancel: CancelFlag?
    private var editTask: Task<Void, Never>?

    private func showEditSummary(_ text: String, kind: BatchSummaryKind) {
        editSummary = text; editSummaryKind = kind
        editSummaryToken &+= 1
        let token = editSummaryToken
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self, self.editSummaryToken == token else { return }
            self.editSummary = nil
        }
    }

    /// リモート削除のコア（単一/複数で共有）。進捗（editProgress）・×中断（cancel）・要約を出す。
    /// キャンセル意味論: 各項目の前で `cancel.isCancelled` を判定＝**残りの未処理分を止める**。×ボタンは
    /// `cancelActiveBatch()`（editCancel＋editTask）を呼ぶため、in-flight の `deleteBook` も Task
    /// キャンセルで打ち切られる（`URLError.cancelled` → 下の catch で「失敗」ではなく「中断」に寄せる。
    /// applyRemotePatchMulti と同じ）。in-flight の 1 件はサーバが commit 済みかどうか曖昧になりうるが、
    /// 次回 `liveReload` で一覧は自己補正され、trash 削除ならファイルは macOS ゴミ箱から手動復旧可能＝
    /// 編集バッチと同じ許容範囲。削除は不可逆なので**処理済みは戻さない**（成功分のみ undo に積む）。
    private func performDeleteBooks(ids: Set<Int>, trash: Bool, cancel: CancelFlag) async {
        guard canDelete, !ids.isEmpty else { return }
        // 編集のまとめ操作と同じく、実行中は通知による一覧の取り直しを抑える（終わりの取り直しを追い越して、
        // 後から断りの理由を消さないように）。どこで戻っても数を戻し、抑えた分が残っていれば取り直しを予約する。
        activeBatchCount += 1
        var didDecrementEarly = false
        defer {
            if !didDecrementEarly { activeBatchCount -= 1 }
            if activeBatchCount == 0, hasPendingLiveEvents { scheduleLiveFlush() }
        }
        let list = Array(ids)
        errorText = nil
        var ok = 0, fail = 0, cancelled = false
        var refusal: String?
        var libraryLocked = false
        var restored: [BookRestoreDTO] = []
        // Fix 1 (Codex High): editProgress は編集/削除で共有される。所有時（editCancel === cancel）のみ書き、
        // 後続バッチに超越された旧タスクの末尾が新タスクの進捗を壊さないようにする。
        if editCancel === cancel { editProgress = (0, list.count) }
        for (i, id) in list.enumerated() {
            if cancel.isCancelled { cancelled = true; break }   // 反復前の中断＝残りを止める
            do {
                let row = try await client.deleteBook(libraryUUID: libraryUUID, bookID: id, trash: trash, libraryToken: libraryToken)
                restored.append(row)
                await coverCache.invalidate(libraryUUID: libraryUUID, bookID: id)
                await RemotePageCache.shared.deleteBook(serverID: serverID, libraryUUID: libraryUUID, bookID: id)
                books.removeAll { $0.id == id }
                ok += 1
            } catch {
                // in-flight delete が編集バッチと同じくキャンセルで URLError.cancelled になった場合は
                // 「失敗」ではなく「中断」に寄せる（applyRemotePatchMulti と同じ扱い）。
                if cancel.isCancelled || Task.isCancelled { cancelled = true; break }
                fail += 1
                // 施錠の 403 は残りも同じ拒否に当たるだけなので、ここで止める。
                if case RemoteClientError.libraryLocked = error { libraryLocked = true; break }
                refusal = refusal ?? Self.refusalMessage(for: error)
            }
            if editCancel === cancel { editProgress = (i + 1, list.count) }
        }
        // 実際に起きた作業の反映（undo・total）は所有権に関係なく行う（消えた本の undo を失わない）。
        if !restored.isEmpty { pushUndo(.restore(restored)) }
        total = max(0, total - ok)
        // ここから先の共有 UI 状態（editProgress/multiSelection/selection/editSummary）は所有時のみ書く。
        // 後続バッチに超越されていれば editCancel !== cancel となり、末尾処理をまるごと skip する。
        // なおユーザーが×で中断した場合は cancel.isCancelled は真だが editCancel === cancel は保たれる
        // ため、従来どおり要約「N削除/K中断」が出る（identity で所有と中断を区別）。
        guard editCancel === cancel else { return }
        editProgress = nil
        multiSelection.removeAll()
        if let sel = selection, !books.contains(where: { $0.id == sel }) { selection = nil }
        var parts = [String(localized: "\(ok) 件削除")]
        if fail > 0 { parts.append(String(localized: "\(fail) 件失敗")) }
        let remaining = max(0, list.count - ok - fail)
        if cancelled || (libraryLocked && remaining > 0) { parts.append(String(localized: "\(remaining) 件中断")) }
        showEditSummary(parts.joined(separator: " / "),
                        kind: cancelled ? .cancelled : (fail > 0 ? .warning : .success))
        // Fix 3 (Codex Medium): cancel された in-flight 削除がサーバでは commit 済みだと、その 1 件が
        // books に残る（catch で removeAll に到達しない）。所有している今だけ liveReload で自己補正する
        // （guard を通っている＝editCancel === cancel。後続バッチがあればそちらが最新化を担当）。
        if libraryLocked {
            presentRemoteError(.libraryLocked)
        } else if let refusal {
            // 一覧の取り直しは成功すると errorText を消す。取り直しの間に届いた変更の分もここで済ませ、理由はその後に
            // 出す（編集と同じ順）。待つ間に別のまとめ操作が始まっていたら、その表示を上書きしない。
            await liveReload()
            guard editCancel === cancel else { return }
            // 最後のまとめ操作なら、数を先に戻してから flush する（戻す前は flush が抑えられる）。
            if activeBatchCount == 1 {
                activeBatchCount -= 1
                didDecrementEarly = true
                if hasPendingLiveEvents { await flushLiveEvents() }
            }
            guard editCancel === cancel else { return }
            errorText = refusal
        } else if cancelled {
            await liveReload()
        }
    }

    /// リモート削除を開始（×中断トークン付き・編集バッチと相互排他）。
    func startBatchDelete(ids: Set<Int>, trash: Bool) {
        guard canDelete, !ids.isEmpty else { return }
        editCancel?.cancel(); editTask?.cancel()
        let flag = CancelFlag(); editCancel = flag
        editTask = Task { [weak self] in await self?.performDeleteBooks(ids: ids, trash: trash, cancel: flag) }
    }

    /// 詳細ペインの複数選択一括編集を開始（RW 必須・×中断トークン付き）。
    func startBatchEdit(ids: Set<Int>, patch: BookPatch) {
        guard canEdit, !ids.isEmpty else { return }
        editCancel?.cancel(); editTask?.cancel()
        let flag = CancelFlag(); editCancel = flag
        editTask = Task { [weak self] in await self?.applyRemotePatchMulti(ids: ids, patch: patch, cancel: flag) }
    }

    /// 実行中の一括編集/削除バッチを中断する（editCancel＋editTask を立てる。両者は共有トークンなので
    /// 編集・削除いずれのバッチにも効く。× ボタンから呼ぶ）。
    func cancelActiveBatch() { editCancel?.cancel(); editTask?.cancel() }

    /// 一律 patch を選択本へ per-book PATCH（replace）。進捗・中断・要約を出す。
    private func applyRemotePatchMulti(ids: Set<Int>, patch: BookPatch, cancel: CancelFlag) async {
        let list = Array(ids)
        guard !list.isEmpty else { return }
        // G12b-3b Task 1: batch 中は各 PATCH が誘発する SSE .bookChanged の自エコー reload が
        // この関数末尾の reload と競合し、transient 失敗で赤バナーが立つ（PATCH 自体は成功）ため抑止する。
        // レビュー指摘対応: startBatchEdit は旧 Task を await せずキャンセル→新 Task 起動するため、
        // 重複実行時に旧 batch の tail が抑止フラグを先にクリアしうる。参照カウントで直す。
        activeBatchCount += 1
        var didDecrementEarly = false
        // 終わりの flush が途中で取り消されて予約が残ったら、次の反映を予約する（削除と同じ）。
        defer {
            if !didDecrementEarly { activeBatchCount -= 1 }
            if activeBatchCount == 0, hasPendingLiveEvents { scheduleLiveFlush() }
        }
        let dto = Self.patchToDTO(patch)
        // G16 A2: 逆 patch は id ごとに PATCH 応答の previous（サーバ pre-image）から作る。
        // 旧サーバ（previous 非対応）向けにのみ、呼び出し前のキャッシュ値をフォールバックとして
        // id ごとに保持しておく（失敗した本は old==current のままなので undo 対象にしない）。
        let cacheFallbacks: [Int: BookPatchDTO] = Dictionary(uniqueKeysWithValues: list.compactMap { id in
            books.first(where: { $0.id == id }).map { (id, Self.inversePatch(applied: dto, old: $0)) }
        })
        errorText = nil
        var ok = 0, fail = 0, cancelled = false
        var refusal: String?
        var appliedInverses: [(bookID: Int, patch: BookPatchDTO)] = []
        // Fix 1 (Codex High): editProgress は編集/削除で共有される。所有時のみ書く（下記末尾も同様）。
        if editCancel === cancel { editProgress = (0, list.count) }
        for (i, id) in list.enumerated() {
            if cancel.isCancelled { cancelled = true; break }
            do {
                let detail = try await client.updateBook(libraryUUID: libraryUUID, bookID: id, patch: dto, libraryToken: libraryToken)
                ok += 1
                let inv: BookPatchDTO?
                if let previous = detail.previous {
                    inv = Self.inversePatch(applied: dto, previous: previous)
                } else {
                    inv = cacheFallbacks[id]
                }
                if let inv { appliedInverses.append((id, inv)) }
            } catch {
                // G21 #4 follow-up: startBatchEdit()/cancelActiveBatch() cancel the in-flight PATCH
                // (editTask?.cancel() + CancelFlag) exactly like the multi-delete SSE race fixed in
                // cdc92d5 — the in-flight updateBook() throws URLError.cancelled → RemoteClientError.cancelled.
                // That is not a genuine failure (403/500/offline), it's this book simply not having been
                // reached before the batch was cut short, so it must fall into "cancelled", not "fail"
                // (mirrors the loop-top `if cancel.isCancelled { cancelled = true; break }` guard).
                if cancel.isCancelled || Task.isCancelled { cancelled = true; break }
                fail += 1
                refusal = refusal ?? Self.limitMessage(for: error)
            }
            if editCancel === cancel { editProgress = (i + 1, list.count) }
        }
        // 実際に適用した分の undo は所有権に関係なく積む（取り消し可能性を失わない）。
        if !appliedInverses.isEmpty { pushUndo(.rePatch(appliedInverses)) }
        // editProgress は共有 UI 状態なので所有時のみクリアする。liveReload/selectBook（一覧・詳細の
        // 最新化）と activeBatchCount/flushLiveEvents（SSE 抑止の参照カウント）は所有権とは別軸なので従来どおり。
        if editCancel === cancel { editProgress = nil }
        await liveReload()                 // 位置保持で一覧を最新化
        if let id = selection { await selectBook(id) }   // 詳細ペインを最新化
        // batch 自前の reload でサーバ真値へ揃えたので、抑止していた自エコー分は捨ててよい。
        // ただし抑止中に他クライアント由来の変更（他ユーザー編集等）も pending に混在しうるため、
        // 最後の batch 終了時にのみ 1 回だけ flush して取りこぼしを回収する。
        // レビュー指摘対応: activeBatchCount はまだこの関数の defer で減算されていないため、
        // ここで == 1 はこの batch が最後（唯一のアクティブ batch）であることを意味する。
        // >1 なら他の batch がまだ走っており、その batch の tail が自分の flush を担当する。
        // 注意: flushLiveEvents() 自体が「activeBatchCount > 0 なら抑止」というガードを持つため、
        // ここでまだ 1（自分自身の分）が残ったまま呼ぶと即座にブロックされ flush が空振りする。
        // そのため、最後の batch と判定した時点で先に 0 まで減算してから flush を呼び、
        // defer 側は didDecrementEarly により二重減算を防ぐ（両ガードの整合を取る）。
        if activeBatchCount == 1 {
            activeBatchCount -= 1
            didDecrementEarly = true
            if pendingLiveReload || pendingLiveStampReload || pendingLiveSelectionRefresh != nil {
                await flushLiveEvents()
            }
        }
        // editSummary も共有 UI 状態なので所有時のみ出す（超越された旧タスクが旧要約を出さない）。
        guard editCancel === cancel else { return }
        // 上の取り直しは成功すると errorText を消すので、断られた理由はその後に出す。
        if let refusal { errorText = refusal }
        var parts = [String(localized: "\(ok) 件更新")]
        if fail > 0 { parts.append(String(localized: "\(fail) 件失敗")) }
        if cancelled { parts.append(String(localized: "\(max(0, list.count - ok - fail)) 件中断")) }
        showEditSummary(parts.joined(separator: " / "), kind: cancelled ? .cancelled : (fail > 0 ? .warning : .success))
    }

    // MARK: - G12b-2: 設定 / シェルフ / 重複

    /// お気に入りシェルフの ID（kind=="favorites"）。shelves 未取得時は nil（呼び出し側は
    /// 必要に応じて loadShelves() 済みであることを前提とする）。
    var favoritesShelfID: Int64? { shelves.first { $0.kind == "favorites" }?.id }

    /// G14: お気に入り所属 book ID（動的トグル判定用・ローカル favoritesBookIDs 同型）。
    var favoriteBookIDs: Set<Int> = []

    /// 選択集合（multiSelection 優先・無ければ selection）が空でなく全てお気に入りなら true。
    var allSelectedAreFavorites: Bool {
        let ids: Set<Int> = multiSelection.isEmpty ? Set(selection.map { [$0] } ?? []) : multiSelection
        return allAreFavorites(ids)
    }

    /// 指定 ids が空でなく全てお気に入りなら true（grid 右クリック等・選択外 ids にも使える汎用版）。
    /// G14 Task 5 レビュー修正: grid の .contextMenu は右クリックで選択を更新しないため、
    /// 選択外の本を右クリックした際は allSelectedAreFavorites（selection/multiSelection 由来）
    /// ではなくトグル対象の ids そのものを判定に使う必要がある。
    func allAreFavorites(_ ids: Set<Int>) -> Bool {
        !ids.isEmpty && ids.isSubset(of: favoriteBookIDs)
    }

    /// G14: お気に入りシェルフの所属 book ID 集合を取得する。favoritesShelfID 未解決時は空にする。
    /// per:500 上限。お気に入りが 500 超は overflow 判定が近似（実運用でまれ・許容）。
    func refreshFavoriteIDs() async {
        // Minor #4: favoriteBookIDs はお気に入り右クリックトグル（edit 専用導線）の判定にのみ使う。
        // read 接続ではトグルが出ないため取得しない（無駄な /books 呼び出しを避ける）。
        // tier 解決前（fail-closed .read）に loadShelves がスキップしても、reload の tier 解決後に
        // 再度呼ばれるため edit 接続では確実に読み込まれる。
        guard canEdit else { favoriteBookIDs = []; return }
        guard let favID = favoritesShelfID else { favoriteBookIDs = []; return }
        if let page = try? await client.fetchBooks(
            libraryUUID: libraryUUID, query: nil, sort: "dateAdded", ascending: false,
            page: 1, per: 500, libraryToken: libraryToken,
            scope: "favorites", scopeId: favID, recentDays: nil, fields: ["id"]) {
            favoriteBookIDs = Set(page.items.map { $0.id })
        }
    }

    /// 取り込み設定を取得（RW 不要・閲覧のみでも表示可）。失敗時は errorText を立て nil。
    func loadImportConfig() async -> ImportConfigDTO? {
        do {
            return try await client.getImportConfig(libraryUUID: libraryUUID, libraryToken: libraryToken)
        } catch {
            errorText = String(localized: "取り込み設定の取得に失敗しました")
            return nil
        }
    }

    /// 取り込み設定を保存（RW 必須）。
    func saveImportConfig(_ dto: ImportConfigDTO) async {
        guard canEdit else { return }
        do {
            _ = try await client.putImportConfig(dto, libraryUUID: libraryUUID, libraryToken: libraryToken)
        } catch {
            errorText = String(localized: "取り込み設定の保存に失敗しました")
        }
    }

    // MARK: - G12b-2c: 監視フォルダ設定

    /// 監視設定を取得（RW 必須ではないが本タブは canEdit で表示）。失敗時は errorText を立て nil。
    func loadWatchConfig() async -> WatchConfigDTO? {
        do { return try await client.fetchWatchConfig(libraryUUID: libraryUUID, libraryToken: libraryToken) }
        catch { errorText = String(localized: "監視設定の取得に失敗しました"); return nil }
    }

    /// 監視設定を保存（RW 必須）。パス検証エラー(400)・権限(403)を文言で提示。成功で適用後 DTO を返す。
    @discardableResult
    func saveWatchConfig(_ dto: WatchConfigDTO) async -> WatchConfigDTO? {
        do { return try await client.putWatchConfig(dto, libraryUUID: libraryUUID, libraryToken: libraryToken) }
        catch let e as RemoteClientError {
            switch e {
            case .badRequest(let msg):
                // サーバは不正パスを含む文言（例「監視フォルダのパスが無効です: /no/such/dir」）を返すので、
                // 複数追加時にどのパスが不正かを提示できるよう、その文言をそのまま出す（A3 smoke 修正）。
                errorText = msg ?? String(localized: "監視フォルダのパスが無効です（ホストに存在しないか、フォルダではありません）")
            case .forbidden: errorText = String(localized: "編集権限がありません")
            // ファイルの場所を指定する操作が閉じた口（サーバの共有の設定）。サーバの文をそのまま出す。
            case .forbiddenWithReason(_, let message): errorText = message
            default: errorText = String(localized: "監視設定の保存に失敗しました")
            }
            return nil
        } catch { errorText = String(localized: "監視設定の保存に失敗しました"); return nil }
    }

    /// 指定フォルダの既存ファイルも取り込む（admin 必須。baseline をクリアして再スキャン）。
    func importExisting(folderID: String) async {
        guard canDelete else { errorText = String(localized: "管理者権限が必要です"); return }
        do { try await client.importExistingInWatchedFolder(folderID: folderID, libraryUUID: libraryUUID, libraryToken: libraryToken) }
        catch let e as RemoteClientError {
            errorText = { if case .forbidden = e { return String(localized: "管理者権限が必要です") } else { return String(localized: "既存取り込みの開始に失敗しました") } }()
        }
        catch { errorText = String(localized: "既存取り込みの開始に失敗しました") }
    }

    // MARK: - G12b-3c: 命名プリセット集合（GET/PUT）

    /// プリセット集合を取得（RW 不要・admin ゲート表示側の責務）。失敗時は errorText を立て nil。
    func loadPresets() async -> PresetSetDTO? {
        do { return try await client.fetchPresets(libraryUUID: libraryUUID, libraryToken: libraryToken) }
        catch { errorText = String(localized: "プリセットの取得に失敗しました"); return nil }
    }

    /// プリセット集合を保存（admin 必須）。成功で適用後 DTO を返す。
    @discardableResult
    func savePresets(_ dto: PresetSetDTO) async -> PresetSetDTO? {
        do { return try await client.putPresets(dto, libraryUUID: libraryUUID, libraryToken: libraryToken) }
        catch let e as RemoteClientError {
            errorText = { if case .forbidden = e { return String(localized: "管理者権限が必要です") } else { return String(localized: "プリセットの保存に失敗しました") } }()
            return nil
        } catch { errorText = String(localized: "プリセットの保存に失敗しました"); return nil }
    }

    // MARK: - G12b-3a: 一般設定・保守・scan-now

    func loadGeneralSettings() async -> GeneralSettingsDTO? {
        do { return try await client.fetchGeneralSettings(libraryUUID: libraryUUID, libraryToken: libraryToken) }
        catch { errorText = String(localized: "一般設定の取得に失敗しました"); return nil }
    }
    @discardableResult
    func saveGeneralSettings(_ dto: GeneralSettingsDTO) async -> GeneralSettingsDTO? {
        do {
            let saved = try await client.putGeneralSettings(dto, libraryUUID: libraryUUID, libraryToken: libraryToken)
            // G2: 表示名を再接続なしで反映（navigationTitle が state.libraryName を直接読むため即時更新）。
            // 空欄はバンドル名フォールバックの既存挙動を壊さないため libraryName を変更しない。
            if !saved.displayName.isEmpty { libraryName = saved.displayName }
            return saved
        }
        catch let e as RemoteClientError {
            errorText = { if case .forbidden = e { return String(localized: "管理者権限が必要です") } else { return String(localized: "一般設定の保存に失敗しました") } }()
            return nil
        } catch { errorText = String(localized: "一般設定の保存に失敗しました"); return nil }
    }
    func runIntegrityCheck() async -> IntegrityCheckDTO? {
        do { return try await client.checkIntegrity(libraryUUID: libraryUUID, libraryToken: libraryToken) }
        catch let e as RemoteClientError {
            errorText = { if case .forbidden = e { return String(localized: "管理者権限が必要です") } else { return String(localized: "データベースの検査に失敗しました") } }()
            return nil
        } catch { errorText = String(localized: "データベースの検査に失敗しました"); return nil }
    }
    @discardableResult
    func runBackupNow() async -> Bool {
        do { try await client.backupNow(libraryUUID: libraryUUID, libraryToken: libraryToken); return true }
        catch let e as RemoteClientError {
            errorText = { if case .forbidden = e { return String(localized: "管理者権限が必要です") } else { return String(localized: "バックアップに失敗しました") } }()
            return false
        } catch { errorText = String(localized: "バックアップに失敗しました"); return false }
    }
    @discardableResult
    func runScanNow() async -> Bool {
        do { try await client.scanWatchedFoldersNow(libraryUUID: libraryUUID, libraryToken: libraryToken); return true }
        catch let e as RemoteClientError {
            errorText = { if case .forbidden = e { return String(localized: "管理者権限が必要です") } else { return String(localized: "スキャンの開始に失敗しました") } }()
            return false
        } catch { errorText = String(localized: "スキャンの開始に失敗しました"); return false }
    }

    // MARK: - G12b-3b: メンテナンス（メタデータ補完・表紙圧縮）

    /// サーバは進捗を fire-and-forget Task で emit するため、まれに `.maintenanceProgress` が
    /// `.maintenanceFinished` の後に届くことがある（順序保証なし）。このゲートが false の間は
    /// progress を無視し、完了で clear 済みの maintenanceJob が遅延イベントで再び埋まって進捗バーが
    /// 止まって見える事故を防ぐ。@ObservationIgnored で View 再描画のトリガーにはしない（内部制御用）。
    @ObservationIgnored private var maintenanceActive = false

    /// 書庫に施錠が掛かっているか（解錠したかは問わない）。サーバは施錠した書庫の保守のイベントの数を 0 にして
    /// 送るので、これが true の間は進み具合を maintenance/status から取り、完了の文に件数を出さない。
    /// 窓を開いたときの `locked` から始め、この窓で施錠を設定・解除したら付け替える。
    /// 別のクライアントの変更は、設定の変化のイベントとつなぎ直しのときに書庫の一覧から読み直す。
    @ObservationIgnored private var lockIsSet: Bool
    /// 書庫の一覧から施錠の状態を読み直している途中か・その間に次の読み直しが求められたか（取得を 1 本に絞る）。
    @ObservationIgnored private(set) var isLockStateRefreshInFlight = false
    @ObservationIgnored private var lockStateNeedsRefetch = false
    /// maintenance/status の取得が進行中か・その間に次の進み具合のイベントが届いたか（取得を 1 本に絞る）。
    @ObservationIgnored private var maintenanceStatusFetchInFlight = false
    @ObservationIgnored private var maintenanceStatusNeedsRefetch = false

    /// 書庫の一覧（`GET /libraries`）から、この書庫に施錠が掛かっているかを読み直して `lockIsSet` に入れる。
    /// 別のクライアントが施錠を設定・解除したとき（設定の変化のイベント）と、つなぎ直したときに呼ぶ。
    /// 取得は 1 本だけにし、その間に求められた分は終わってから 1 回取り直す。取れなければ変えない。
    private func refreshLockStateFromServer() async {
        if isLockStateRefreshInFlight { lockStateNeedsRefetch = true; return }
        isLockStateRefreshInFlight = true
        defer { isLockStateRefreshInFlight = false }
        repeat {
            lockStateNeedsRefetch = false
            guard let libraries = try? await client.listLibraries(),
                  let entry = libraries.first(where: { $0.id == libraryUUID }) else { return }
            if entry.locked, libraryToken == nil {
                // 別の場所で施錠された。操作を待たずに解錠フォームを出す。
                invalidateLibraryToken()
                continue
            }
            if entry.locked, !lockIsSet { forgetFacetValues() }
            // 解錠フォームの間は `watchForUnlock` が扱う（`lockIsSet` も、一覧へ戻すときに一緒に変える）。
            guard !isLockedOut else { continue }
            lockIsSet = entry.locked
            // 鍵は残す。次に別のパスワードで施錠されたら、その鍵は断られて解錠フォームになる。
            locked = entry.locked
            // 施錠が外れたと分かったら、施錠の文だけを消す。
            if !entry.locked,
               errorText == Self.lockedWithoutKeyMessage || errorText == Self.message(for: .libraryLocked) {
                errorText = nil
            }
        } while lockStateNeedsRefetch
    }

    /// 施錠した書庫の保守の進み具合を maintenance/status から取って `maintenanceJob` に入れる。
    /// 進み具合のイベントは本ごとに届きうるので、取得は 1 本だけにし、その間に届いた分は終わってから 1 回取り直す。
    private func refreshMaintenanceProgressFromStatus() async {
        if maintenanceStatusFetchInFlight { maintenanceStatusNeedsRefetch = true; return }
        maintenanceStatusFetchInFlight = true
        defer { maintenanceStatusFetchInFlight = false }
        repeat {
            maintenanceStatusNeedsRefetch = false
            guard let reply = try? await client.fetchMaintenanceStatus(libraryUUID: libraryUUID,
                                                                       libraryToken: libraryToken) else { return }
            // 待つ間に完了・中断していたら埋め戻さない（上の maintenanceActive ゲートと同じ理由）。
            guard maintenanceActive, reply.running, let job = reply.job else { return }
            maintenanceJob = MaintenanceUIState(job: job, done: reply.done ?? 0, total: reply.total ?? 0)
        } while maintenanceStatusNeedsRefetch && maintenanceActive
    }

    /// runCompleteMetadata / runCompressCovers 共通本体。job 名・開始 API 呼び出し・失敗文言のみが異なる。
    private func runMaintenance(job: String, failureMessage: String, start: () async throws -> Void) async {
        guard canDelete else { errorText = String(localized: "管理者権限が必要です"); return }
        // M2: finished が 202 応答を追い越しても取りこぼさないよう、await の前に gate を立てる。
        maintenanceActive = true
        maintenanceJob = MaintenanceUIState(job: job, done: 0, total: 0)
        do {
            try await start()
        } catch let e as RemoteClientError {
            maintenanceActive = false; maintenanceJob = nil   // 起動失敗 → gate を戻す
            errorText = Self.maintenanceMessage(for: e)
        } catch {
            maintenanceActive = false; maintenanceJob = nil
            errorText = failureMessage
        }
    }
    func runCompleteMetadata() async {
        await runMaintenance(job: "complete-metadata", failureMessage: String(localized: "メタデータ補完の開始に失敗しました")) {
            try await client.startCompleteMetadata(libraryUUID: libraryUUID, libraryToken: libraryToken)
        }
    }
    func runCompressCovers() async {
        await runMaintenance(job: "compress-covers", failureMessage: String(localized: "表紙の再生成の開始に失敗しました")) {
            try await client.startCompressCovers(libraryUUID: libraryUUID, libraryToken: libraryToken)
        }
    }
    func cancelMaintenance() async {
        do {
            try await client.cancelMaintenance(libraryUUID: libraryUUID, libraryToken: libraryToken)
            // I1: 楽観的に UI を解除する。ジョブがサーバ側でまだ走っていても、その finish が出す
            // structureChanged で一覧は更新される。finished を取りこぼしても手動で復帰できる escape hatch。
            maintenanceActive = false
            maintenanceJob = nil
        } catch {
            // 中断要求の失敗は握る（finished が来れば解決）。UI はそのまま。
        }
    }

    private static func maintenanceMessage(for e: RemoteClientError) -> String {
        if case .forbidden = e { return String(localized: "管理者権限が必要です") }
        if case .server(let code) = e, code == 409 { return String(localized: "別のメンテナンスが実行中です") }
        return String(localized: "メンテナンスの開始に失敗しました")
    }

    /// ライブラリロックを設定・変更（admin 必須）。
    /// G27a Task6: `currentPassword` は既存ロックの変更時のみ必須（サーバが既存ハッシュの
    /// 有無で要否を判定する）。誤り/未指定で拒否されたら「現在のパスワードが違います」
    /// として区別する（他の失敗と混同させない）。
    /// 設定できたら同じパスワードで解錠して鍵を受け取り、この窓は一覧のまま使い続ける。鍵を取れなくても施錠は
    /// 成功なので true を返し、解錠フォームを出す。
    func setLibraryLock(password: String, currentPassword: String? = nil) async -> Bool {
        guard canDelete else { return false }   // lock=admin
        isSettingLock = true
        lockSeenWhileSettingLock = false
        defer {
            isSettingLock = false
            if lockSeenWhileSettingLock { invalidateLibraryToken() }
            // 待たせていた変更の通知を反映する。
            if !isLockedOut, hasPendingLiveEvents { scheduleLiveFlush() }
        }
        do {
            try await client.setLock(password: password, currentPassword: currentPassword,
                                     libraryUUID: libraryUUID, libraryToken: libraryToken)
            lockIsSet = true
            do {
                libraryToken = try await client.unlock(libraryUUID: libraryUUID, password: password)
                locked = true
                lockSeenWhileSettingLock = false
            } catch {
                Self.lockLog.warning("unlock after setting the lock failed: \(Self.logSummary(error), privacy: .public)")
                lockSeenWhileSettingLock = true   // 鍵が無いので解錠フォームにする
            }
            showEditSummary(String(localized: "ロックを設定しました"), kind: .success)
            return true
        } catch {
            errorText = Self.lockChangeFailureMessage(for: error, fallback: String(localized: "ロックの設定に失敗しました"))
            return false
        }
    }

    /// ライブラリロックを解除（admin 必須）。
    /// G27a Task6: `currentPassword` は既存ロックがある場合のみ必須。誤り/未指定は 403 で
    /// 拒否される（「現在のパスワードが違います」として区別する）。
    func clearLibraryLock(currentPassword: String? = nil) async -> Bool {
        guard canDelete else { return false }
        do {
            try await client.clearLock(currentPassword: currentPassword,
                                       libraryUUID: libraryUUID, libraryToken: libraryToken)
            lockIsSet = false
            showEditSummary(String(localized: "ロックを解除しました"), kind: .success)
            return true
        } catch {
            errorText = Self.lockChangeFailureMessage(for: error, fallback: String(localized: "ロックの解除に失敗しました"))
            return false
        }
    }

    /// 施錠の変更・解除の失敗を画面の文にする。パスワード違いと、ほかの理由の 403（古いサーバのパスワード違いを含む）を分け、
    /// 429 はパスワードの試行が多すぎる（解錠と同じ数で締め出された・照合中の試行が多い）。
    static func lockChangeFailureMessage(for error: Error, fallback: String) -> String {
        switch error as? RemoteClientError {
        case .wrongPassword?: return String(localized: "現在のパスワードが違います")
        case .forbidden?: return String(localized: "変更できませんでした。現在のパスワードか、権限・接続先の設定を確かめてください")
        case .server(429)?: return passwordAttemptsLimitedMessage
        default: return fallback
        }
    }

    /// 429（パスワードの試行が多すぎる）の文。解錠と施錠の変更・解除で使う。
    static var passwordAttemptsLimitedMessage: String {
        String(localized: "パスワードの試行が多すぎます。しばらく待ってからやり直してください。")
    }

    /// 選択本を指定シェルフへ追加（RW 必須）。
    func addSelectionToShelf(_ shelfID: Int64, ids: Set<Int>) async {
        guard canEdit, !ids.isEmpty else { return }
        do {
            try await client.addBooksToShelf(shelfID: shelfID, bookIDs: Array(ids), libraryUUID: libraryUUID, libraryToken: libraryToken)
            showEditSummary(String(localized: "\(ids.count) 件をシェルフに追加"), kind: .success)
        } catch {
            errorText = Self.limitMessage(for: error) ?? String(localized: "シェルフへの追加に失敗しました")
        }
    }

    /// 選択本を指定シェルフから除外（RW 必須）。現在シェルフ表示中なら一覧から消えるよう reload する。
    func removeSelectionFromShelf(_ shelfID: Int64, ids: Set<Int>) async {
        guard canEdit, !ids.isEmpty else { return }
        do {
            try await client.removeBooksFromShelf(shelfID: shelfID, bookIDs: Array(ids), libraryUUID: libraryUUID, libraryToken: libraryToken)
            await liveReload()   // 読み込んだ範囲・ページを保つ
            showEditSummary(String(localized: "\(ids.count) 件をシェルフから除外"), kind: .success)
        } catch {
            errorText = Self.limitMessage(for: error) ?? String(localized: "シェルフからの除外に失敗しました")
        }
    }

    /// お気に入りシェルフへの追加/除外を切り替える（RW 必須）。favoritesShelfID が未解決なら
    /// errorText を出して何もしない（呼び出し側は事前に loadShelves() 済みであること）。
    func toggleFavorite(ids: Set<Int>, add: Bool) async {
        guard canEdit, !ids.isEmpty, let fid = favoritesShelfID else {
            if favoritesShelfID == nil { errorText = String(localized: "お気に入りシェルフが見つかりません") }
            return
        }
        if add { await addSelectionToShelf(fid, ids: ids) } else { await removeSelectionFromShelf(fid, ids: ids) }
        // G14 fu: サイドバーのお気に入り件数は ShelfDTO.bookCount（listShelves 由来）なので、
        // loadShelves で shelves を取り直さないと更新されない（smoke バグ1）。loadShelves は
        // refreshCounts / refreshFavoriteIDs（動的トグル判定の再取得）も内包する。
        await loadShelves()
        // loadShelves 内の再取得がサーバ反映ラグ/キャッシュで所属を取りこぼしても、トグル直後の
        // ラベルが確実に正しくなるよう favoriteBookIDs を楽観更新（source of truth を上書きしない
        // 加減算・最後に適用して勝たせる）。smoke バグ2 の値側の担保。
        if add { favoriteBookIDs.formUnion(ids) } else { favoriteBookIDs.subtract(ids) }
    }

    /// 重複スキャンを実行（RW 必須）。失敗時は errorText を立て nil。
    func scanDuplicatesNow() async -> DuplicateScanReply? {
        guard canEdit else { return nil }
        do {
            return try await client.scanDuplicates(libraryUUID: libraryUUID, libraryToken: libraryToken)
        } catch {
            errorText = Self.limitMessage(for: error) ?? String(localized: "重複スキャンに失敗しました")
            return nil
        }
    }

    // MARK: - 4.2c-6a: スタンプ（サーバ定義同期＋一括適用）

    /// サーバ常駐のスタンプ定義キャッシュ（dbColumn→値配列）。library open 時に GET、編集で PUT。
    private(set) var stampDefinitions: [String: [String]] = [:]

    /// サーバからスタンプ定義を取得してキャッシュする。取れなければ前の定義を残し、書庫を見る資格を失ったときだけ空にする。
    func loadStampDefinitions() async {
        do {
            guard try await rereadStampDefinitions() else { return }
            // 保存の間は、保存中の変更を画面に残す（最後の保存が終わったときに `savedStampDefinitions` へそろえる）。
            if stampSavesInFlight == 0 { stampDefinitions = savedStampDefinitions }
        } catch {}   // 空にする場合は `rereadStampDefinitions` が済ませている
    }

    // MARK: - 4.2c-9: レート（R 可・共有評価）

    /// 指定本のレートを更新（R 可・共有評価）。成功後に一覧/詳細を更新。失敗は errorText に出す。
    func setRating(ids: [Int], _ stars: Int) {
        guard !ids.isEmpty else { return }
        Task {
            var failed = false
            for id in ids {
                do {
                    try await client.setRating(libraryUUID: libraryUUID, bookID: id, rating: stars, libraryToken: libraryToken)
                } catch {
                    failed = true
                }
            }
            await liveReload()   // 読み込んだ範囲・ページを保つ
            if let sel = selection, ids.contains(sel) { await selectBook(sel) }
            if failed { errorText = String(localized: "レートの更新に失敗しました") }
        }
    }

    /// メニュー(⌘0–5)用。選択集合（multiSelection 優先・無ければ selection）へレート適用。
    func setRatingForSelection(_ stars: Int) {
        let ids: [Int] = multiSelection.isEmpty ? (selection.map { [$0] } ?? []) : Array(multiSelection)
        setRating(ids: ids, stars)
    }

    /// grid 右クリック等・ids を明示指定して bookType を適用（G12b-1 whole-branch fix）。
    /// ids.count == 1 なら単体 PATCH、複数なら一括編集（進捗/中断付き）。
    func setBookType(ids: Set<Int>, _ type: Int) {
        guard canEdit else { return }
        guard !ids.isEmpty else { return }
        if ids.count == 1, let only = ids.first {
            Task { await applyRemotePatch(bookID: only, patch: BookPatch(bookType: type)) }
        } else {
            startBatchEdit(ids: ids, patch: BookPatch(bookType: type))
        }
    }

    /// 右クリック「種類」submenu 用。選択集合（multiSelection 優先・無ければ selection）へ bookType 適用。
    func setBookTypeForSelection(_ type: Int) {
        let ids: Set<Int> = multiSelection.isEmpty ? Set(selection.map { [$0] } ?? []) : multiSelection
        setBookType(ids: ids, type)
    }

    /// 指定本の未読(unseen)を更新（R 可・共有閲覧状態）。失敗は errorText に出す。
    func setUnseen(ids: [Int], _ value: Bool) {
        guard !ids.isEmpty else { return }
        Task {
            var failed = false
            for id in ids {
                do {
                    try await client.setUnseen(libraryUUID: libraryUUID, bookID: id, unseen: value, libraryToken: libraryToken)
                } catch {
                    failed = true
                }
            }
            await liveReload()   // 読み込んだ範囲・ページを保つ
            if let sel = selection, ids.contains(sel) { await selectBook(sel) }
            if failed { errorText = String(localized: "未読状態の更新に失敗しました") }
        }
    }

    /// grid 右クリック等・ids を明示指定して先頭本の unseen を反転して ids 全体へ適用（G12b-1 whole-branch fix）。
    func toggleUnread(ids: Set<Int>) {
        guard !ids.isEmpty else { return }
        let first = books.first(where: { ids.contains($0.id) })
        let newValue = first.map { !$0.unseen } ?? true
        setUnseen(ids: Array(ids), newValue)
    }

    /// メニュー(⌘T)用。選択集合の先頭本の unseen を反転して全選択へ適用（ローカル同等）。
    func toggleUnreadForSelection() {
        let ids: Set<Int> = multiSelection.isEmpty ? Set(selection.map { [$0] } ?? []) : multiSelection
        toggleUnread(ids: ids)
    }

    // MARK: - 4.2c-8: ラベル同期

    /// サーバのラベルカスタマイズを取得（失敗時は空）。View が settings の override にセットする。
    func fetchLabels() async -> LabelSettingsDTO {
        (try? await client.fetchLabelSettings(libraryUUID: libraryUUID, libraryToken: libraryToken))
            ?? LabelSettingsDTO(customFieldLabels: [:], customBookTypeLabels: [:])
    }

    /// ラベルを保存（RW）。成功で保存後の DTO を返す。失敗は throws（呼び出し側でエラー表示）。
    func saveLabels(customFieldLabels: [String: String], customBookTypeLabels: [String: String]) async throws -> LabelSettingsDTO {
        try await client.putLabelSettings(
            libraryUUID: libraryUUID,
            customFieldLabels: customFieldLabels,
            customBookTypeLabels: customBookTypeLabels,
            libraryToken: libraryToken)
    }

    /// 選択本へスタンプ値を append 適用（サーバ一括 API・単一リクエスト）。
    func applyStamp(field: StampField, value: String) {
        _ = sendStamp(field: field, value: value, clear: false)
    }

    /// 選択本の当該スタンプフィールドを消去（サーバ一括 API）。
    func clearStamp(field: StampField) {
        _ = sendStamp(field: field, value: nil, clear: true)
    }

    /// 画面の値は先に書き換えず、送った後に（失敗しても）一覧と詳細をサーバから取り直す。
    private func sendStamp(field: StampField, value: String?, clear: Bool) -> Task<Void, Never>? {
        guard canEdit, !multiSelection.isEmpty else { return nil }
        let ids = Array(multiSelection)
        return Task {
            var failure: String?
            do {
                _ = try await client.applyStamp(libraryUUID: libraryUUID, field: field.dbColumn,
                                                value: value, clear: clear, bookIDs: ids, libraryToken: libraryToken)
            } catch RemoteClientError.libraryLocked {
                presentRemoteError(.libraryLocked)
                return
            } catch {
                failure = Self.stampFailureMessage(for: error, fallback: String(localized: "スタンプの適用に失敗しました"))
            }
            await liveReload()   // 読み込んだ範囲・ページを保つ
            if let id = selection { await selectBook(id) }
            // 取り直しは成功すると errorText を消すので、失敗の文はその後に出す。取り直しで施錠が分かったら、その文を残す。
            if let failure, !isLockedOut { errorText = failure }
        }
    }

    /// スタンプの適用・定義の保存に失敗したときの文。取り消しは nil（何も出さない）。施錠は呼び手が先に扱う。
    private static func stampFailureMessage(for error: any Error, fallback: String) -> String? {
        if Cancellation.isCancellation(error) { return nil }
        if case RemoteClientError.forbidden = error { return String(localized: "編集権限がありません") }
        return limitMessage(for: error) ?? fallback
    }

    /// 保存中の定義の数と、サーバにあると分かっている定義（保存が 1 つも無いときに始めた時点の値から始める）。
    @ObservationIgnored private(set) var stampSavesInFlight = 0
    @ObservationIgnored private var savedStampDefinitions: [String: [String]] = [:]
    /// 定義の要求に送った順で振る番号と、結果を `savedStampDefinitions` に入れた最後の保存・取得の番号。遅れて届いた古い結果を捨てる。
    @ObservationIgnored private var stampRequestNumber = 0
    @ObservationIgnored private var lastStampSave = 0
    @ObservationIgnored private var lastStampFetch = 0
    /// サーバの定義が取れているか（1 つも無い書庫でも、取れていれば true）。保存は一覧の全体を置き換えるので、
    /// 取れていない間は保存しない。
    @ObservationIgnored private var stampDefinitionsLoaded = false
    /// 定義を捨てた回数。捨てる前に始めた取得と保存の結果を入れないために見る。
    @ObservationIgnored private var stampDefinitionsGeneration = 0

    /// 書庫を見る資格を失ったので、定義を捨てて「取れていない」に戻す。進んでいる保存は、もう画面の定義に関わらない。
    private func forgetStampDefinitions() {
        stampDefinitions = [:]
        savedStampDefinitions = [:]
        stampDefinitionsLoaded = false
        stampSavesInFlight = 0
        stampDefinitionsGeneration += 1
    }

    /// サーバの定義を取り、`savedStampDefinitions` に入れる。古い結果（待つ間に別の保存が成功した・後から始めた取得が
    /// 先に入った・定義を捨てた）は入れずに false を返す。書庫を見る資格を失った失敗なら、定義を捨ててから投げる。
    private func rereadStampDefinitions() async throws -> Bool {
        stampRequestNumber += 1
        let number = stampRequestNumber, saveBefore = lastStampSave, generation = stampDefinitionsGeneration
        func isCurrent() -> Bool {
            lastStampSave == saveBefore && number > lastStampFetch && generation == stampDefinitionsGeneration
        }
        let current: [String: [String]]
        do {
            current = try await client.fetchStampDefinitions(libraryUUID: libraryUUID, libraryToken: libraryToken)
        } catch {
            if isCurrent(), Self.lostLibraryAccess(error) {
                lastStampFetch = number
                forgetStampDefinitions()
            }
            throw error
        }
        guard isCurrent() else { return false }
        lastStampFetch = number
        savedStampDefinitions = current
        stampDefinitionsLoaded = true
        return true
    }

    /// 定義が取れるのを待っている変更（頼まれた順）と、同時に送ったスタンプの適用。空でない間は、取り直しが 1 つ進んでいる。
    @ObservationIgnored private var waitingStampEdits:
        [(change: (inout [String: [String]]) -> Void, applyTask: Task<Void, Never>?)] = []

    /// 定義を変えて保存する。取れていなければ 1 回だけ取り直し、取れた定義に変更を当てる。それでも取れなければ、
    /// 保存も画面の変更もせずに文を出す（施錠なら解錠の画面）。
    private func editStampDefinitions(alongside applyTask: Task<Void, Never>? = nil,
                                      _ change: @escaping (inout [String: [String]]) -> Void) {
        if stampDefinitionsLoaded {
            var defs = stampDefinitions
            change(&defs)
            saveStampDefinitions(defs, alongside: [applyTask].compactMap(\.self))
            return
        }
        waitingStampEdits.append((change, applyTask))
        guard waitingStampEdits.count == 1 else { return }
        Task {
            var failure: (any Error)?
            do {
                if try await rereadStampDefinitions(), stampSavesInFlight == 0 { stampDefinitions = savedStampDefinitions }
            } catch {
                failure = error
            }
            let edits = waitingStampEdits, applyTasks = edits.compactMap(\.applyTask)
            waitingStampEdits = []
            // 待つ間に別の取得で取れていれば、この取り直しの結果によらず進める。
            if stampDefinitionsLoaded {
                // 1 回の保存にまとめる。同時に別々に送ると、届く順が入れ替わったときに後の変更を失う。
                var defs = stampDefinitions
                for edit in edits { edit.change(&defs) }
                saveStampDefinitions(defs, alongside: applyTasks)
                return
            }
            if case RemoteClientError.libraryLocked? = failure { presentRemoteError(.libraryLocked) }
            guard !isLockedOut else { return }
            let text = String(localized: "スタンプの一覧を読み込めていないため、保存できませんでした")
            errorText = text
            await showAgain(text, after: applyTasks)
        }
    }

    /// 同時に送ったスタンプの適用は、終わりの一覧の取り直しで文を消す。終わるのを待ち、消えていたらもう一度出す。
    private func showAgain(_ text: String, after applyTasks: [Task<Void, Never>]) async {
        guard !applyTasks.isEmpty else { return }
        for task in applyTasks { await task.value }
        if errorText == nil, !isLockedOut { errorText = text }
    }

    /// 定義を画面に入れてからサーバへ保存する。失敗したら文を出し、サーバの定義を取り直す（取れなければ保存の前の定義）。
    /// 保存が重なっている間は画面を戻さず、最後の 1 つが終わったときにサーバの定義へそろえる。
    /// 保存の間に定義を捨てたら（資格を失った）、結果を画面に入れない。その保存が成功していたら定義を取り直す。
    /// `applyTasks` は同時に送ったスタンプの適用。その取り直しが文を消すので、終わってからもう一度出す。
    private func saveStampDefinitions(_ defs: [String: [String]], alongside applyTasks: [Task<Void, Never>]) {
        if stampSavesInFlight == 0 { savedStampDefinitions = stampDefinitions }
        stampSavesInFlight += 1
        stampDefinitions = defs
        stampRequestNumber += 1
        let number = stampRequestNumber, generation = stampDefinitionsGeneration
        Task {
            var failure: String?
            do {
                let saved = try await client.putStampDefinitions(defs, libraryUUID: libraryUUID, libraryToken: libraryToken)
                if generation != stampDefinitionsGeneration {
                    // 捨てた後に取った定義は、この保存より前のものかもしれない。取り直すまで、それを元に保存しない。
                    stampDefinitionsLoaded = false
                    if !isLockedOut { await loadStampDefinitions() }
                } else if number > lastStampSave {
                    lastStampSave = number
                    savedStampDefinitions = saved
                }
            } catch {
                if case RemoteClientError.libraryLocked = error {
                    presentRemoteError(.libraryLocked)
                } else {
                    failure = Self.stampFailureMessage(for: error, fallback: String(localized: "スタンプの保存に失敗しました"))
                    if let failure, !isLockedOut { errorText = failure }
                }
                if !isLockedOut, generation == stampDefinitionsGeneration {
                    do {
                        _ = try await rereadStampDefinitions()
                    } catch RemoteClientError.libraryLocked {
                        presentRemoteError(.libraryLocked)
                    } catch {}   // 取れなければ `savedStampDefinitions` のまま戻す
                }
            }
            if generation == stampDefinitionsGeneration {
                stampSavesInFlight -= 1
                if stampSavesInFlight == 0 { stampDefinitions = savedStampDefinitions }
            }
            if let failure { await showAgain(failure, after: applyTasks) }
        }
    }

    /// スタンプ定義を追加（重複 skip）→ サーバ PUT。選択があれば併せて適用。RW 必須。
    func addStampDefinition(field: StampField, value: String) {
        guard canEdit else { return }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        // 適用は、定義が取れるのを待たずに今の選択へ送る（定義を保存できなくても適用する）。
        let applyTask = sendStamp(field: field, value: trimmed, clear: false)
        editStampDefinitions(alongside: applyTask) { defs in
            if defs[field.dbColumn]?.contains(trimmed) != true { defs[field.dbColumn, default: []].append(trimmed) }
        }
    }

    // MARK: - 4.2c-6b: リモート表紙/クロップ編集

    /// 表紙候補（アーカイブのページ名一覧）。
    func coverCandidates(bookID: Int) async -> [String] {
        do {
            return try await client.fetchCoverCandidates(libraryUUID: libraryUUID, bookID: bookID, libraryToken: libraryToken).entries
        } catch {
            // G54-S3e 最終レビュー: シートを閉じた等で打ち切られた in-flight リクエストは異常ではない。ログしない。
            if case RemoteClientError.cancelled = error { return [] }
            Self.coverLog.warning("coverCandidates failed bookID=\(bookID, privacy: .public) error=\(Self.logSummary(error), privacy: .public)")
            return []
        }
    }

    /// 選択ページのプレビュー画像（クロップ編集用・maxw=800）。
    func entryImage(bookID: Int, name: String) async -> NSImage? {
        do {
            let data = try await client.fetchEntryImage(
                libraryUUID: libraryUUID, bookID: bookID, name: name, maxw: 800, libraryToken: libraryToken)
            guard let image = NSImage(data: data) else {
                Self.coverLog.warning("entryImage undecodable bookID=\(bookID, privacy: .public) bytes=\(data.count, privacy: .public)")
                return nil
            }
            return image
        } catch {
            // G54-S3e 最終レビュー: シートを閉じた等で打ち切られた in-flight リクエストは異常ではない。ログしない。
            if case RemoteClientError.cancelled = error { return nil }
            Self.coverLog.warning("entryImage failed bookID=\(bookID, privacy: .public) error=\(Self.logSummary(error), privacy: .public)")
            return nil
        }
    }

    /// 表紙更新（coverImageName/coverCropRect）。成功後は表紙キャッシュ無効化＋再読込で反映。
    /// 失敗は `errorText` に文を出してから投げ直す。呼び手は、表紙が変わらなかったときに切り抜きを続けて送らない。
    func setRemoteCover(bookID: Int, coverImageName: String?, setName: Bool, cropJSON: String?, setCrop: Bool) async throws {
        do {
            _ = try await client.setRemoteCover(
                libraryUUID: libraryUUID, bookID: bookID,
                coverImageName: coverImageName, setName: setName,
                coverCropRectJSON: cropJSON, setCrop: setCrop, libraryToken: libraryToken)
            await coverCache.invalidate(libraryUUID: libraryUUID, bookID: bookID)
            // 表紙差し替えは表紙キャッシュのみ無効化（本文ページの L2 キャッシュは温存）。
            await RemotePageCache.shared.deleteCovers(serverID: serverID, libraryUUID: libraryUUID, bookID: bookID)
            // G4c: reload 完了後に bump する（L1 が版付きキーのため、reload の suspend 中に旧
            // coverVersion で描画が走ると版なし invalidate が空振りした stale エントリを引く窓があった）。
            await liveReload()   // 読み込んだ範囲・ページを保つ
            downloadedVersion &+= 1   // grid/list セルの表紙再評価トリガ
            coverVersion &+= 1        // 詳細ペイン表紙の再描画/再取得トリガ（メタ不変でも）
            if selection == bookID { await selectBook(bookID) }
        } catch {
            if case RemoteClientError.forbidden = error { errorText = String(localized: "編集権限がありません") }
            else if case RemoteClientError.badRequest(let message?) = error, !message.isEmpty {
                errorText = message   // 画像として読めないなど。サーバが Accept-Language で訳した文
            } else { errorText = String(localized: "表紙の更新に失敗しました") }
            throw error
        }
    }

    /// G21 #5: 1 冊の表紙を今のファイルから作り直す（リモート・RW）。外部表紙の本はサーバ側で
    /// no-op になるため、成功応答でも表紙キャッシュ無効化＋リロードを行って現状表示に揃える
    /// （no-op かどうかをここで判定する必要はない＝冪等）。
    func regenerateCover(bookID: Int) async {
        do {
            _ = try await client.regenerateCover(libraryUUID: libraryUUID, bookID: bookID, libraryToken: libraryToken)
            await coverCache.invalidate(libraryUUID: libraryUUID, bookID: bookID)
            await RemotePageCache.shared.deleteCovers(serverID: serverID, libraryUUID: libraryUUID, bookID: bookID)
            await liveReload()   // 読み込んだ範囲・ページを保つ
            downloadedVersion &+= 1   // grid/list セルの表紙再評価トリガ
            coverVersion &+= 1        // 詳細ペイン表紙の再描画/再取得トリガ（メタ不変でも）
            if selection == bookID { await selectBook(bookID) }
        } catch {
            // Review follow-up Important #2: 対応不可な形式（動画・epub・txt 等）はサーバが
            // 400 + message を返すので、それをそのまま出す（旧実装は 500 で一律「失敗しました」だった）。
            if case RemoteClientError.forbidden = error { errorText = String(localized: "編集権限がありません") }
            else if case RemoteClientError.badRequest(let message) = error {
                errorText = message ?? String(localized: "表紙の再生成に失敗しました")
            } else { errorText = String(localized: "表紙の再生成に失敗しました") }
        }
    }

    /// G4b: 外部画像を表紙にアップロード（リモート・RW）。成功で表紙キャッシュ無効化＋リロード。
    /// PDF は 1 ページ目を画像にして送る（`RemoteCoverPayload`）。描けなければ送らずに失敗の文を出す。
    func setRemoteExternalCover(bookID: Int, imageData: Data, cropJSON: String?) async {
        do {
            let payload = try await RemoteCoverPayload.bytesToSend(for: imageData)
            _ = try await client.setCoverImage(
                libraryUUID: libraryUUID, bookID: bookID,
                imageData: payload, cropJSON: cropJSON, libraryToken: libraryToken)
            await coverCache.invalidate(libraryUUID: libraryUUID, bookID: bookID)
            await RemotePageCache.shared.deleteCovers(serverID: serverID, libraryUUID: libraryUUID, bookID: bookID)
            // G4c: reload 完了後に bump する（L1 が版付きキーのため、reload の suspend 中に旧
            // coverVersion で描画が走ると版なし invalidate が空振りした stale エントリを引く窓があった）。
            await liveReload()   // 読み込んだ範囲・ページを保つ
            downloadedVersion &+= 1
            coverVersion &+= 1        // 詳細ペイン表紙の再描画/再取得トリガ（@external 差し替えでメタ不変でも）
            if selection == bookID { await selectBook(bookID) }
        } catch {
            if case RemoteClientError.forbidden = error { errorText = String(localized: "編集権限がありません") }
            else if case RemoteClientError.server(413) = error { errorText = String(localized: "画像が大きすぎます（30MB まで）") }
            else { errorText = Self.limitMessage(for: error) ?? String(localized: "表紙の更新に失敗しました") }
        }
    }

    /// 詳細ペインからの失敗を一覧の上の帯に出す。使えない PDF だけを扱い、ほかは今までどおり出さない。
    func presentDetailPaneError(_ error: AppError) {
        if case .unusableCoverPDF = error { errorText = error.localizedDescription }
    }

    /// スタンプ定義を削除 → サーバ PUT。ショートカット定義のみ除去（本メタは不変）。RW 必須。
    func deleteStampDefinition(field: StampField, value: String) {
        guard canEdit else { return }
        editStampDefinitions { defs in
            if let i = defs[field.dbColumn]?.firstIndex(of: value) { defs[field.dbColumn]?.remove(at: i) }
        }
    }

    /// 混雑の後の取り直しの前の待ち（秒）。試験で差し替える。
    @ObservationIgnored var busyRetrySleep: @Sendable (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }

    /// 混雑の後の取り直しの前に待つ、最長の秒数。サーバがもっと長く伝えても、画面をそれ以上待たせない。
    private static let maxBusyRetryWait: TimeInterval = 10

    /// サーバが混み合っていたら、伝えられた秒数（最長 `maxBusyRetryWait`）の後に 1 回だけ取り直す。
    /// 待つ間に取り消されたら取り直さずに投げる。
    private func retryingOnceWhenBusy<T>(_ fetch: () async throws -> T) async throws -> T {
        do {
            return try await fetch()
        } catch RemoteClientError.limited(RequestLimitCode.busy.rawValue, _, let retryAfter) {
            let wait = retryAfter ?? TimeInterval(RequestLimitCode.defaultRetryAfterSeconds)
            try await busyRetrySleep(min(wait, Self.maxBusyRetryWait))
            try Task.checkCancellation()
            return try await fetch()
        }
    }

    /// 共有ファセット pane の facetValues クロージャ用。サーバが混み合っていたら、伝えられた秒数の後に 1 回だけ
    /// 取り直す。それでも取れない・ほかの失敗・待つ間の取り消しでは、同じ条件で最後に取れた値を返す
    /// （ほかの端末の編集のたびに取り直すので、一時的な失敗で列を空にしない）。無ければ空。
    /// 書庫を見る資格を失った失敗（施錠・権限なしなど）では全部の列の、ほかの一時的でない失敗ではこの列の
    /// 前の値を捨てて空にする。
    func facetValues(_ columnSQL: String, _ upper: [(String, String)]) async -> [String] {
        let (scope, scopeId, recentDays) = scopeParams()
        let filter = filterState
        // G76（spec §4.7）: ブラウザ区画も一覧と同じく最後に通った検索語で読む（打ちかけ・壊れた語で空にしない）。
        let query = acceptedSearchQuery.isEmpty ? nil : acceptedSearchQuery
        let condition = FacetCondition(scope: scope, scopeId: scopeId, recentDays: recentDays, filter: filter,
                                       upper: upper.map { [$0.0, $0.1] }, query: query)
        let generation = facetValuesGeneration
        do {
            let values = try await retryingOnceWhenBusy {
                try await client.facetValues(
                    libraryUUID: libraryUUID, field: columnSQL, scope: scope, scopeId: scopeId, recentDays: recentDays,
                    filter: filter, browse: upper.map { BrowseConstraint(column: $0.0, value: $0.1) },
                    q: query, libraryToken: libraryToken)
            }
            // 待つ間に捨てられていたら（施錠など）、その前に出した要求の値は覚えず、画面にも出さない。
            guard generation == facetValuesGeneration else { return [] }
            lastFacetValues[columnSQL] = (condition, values)
            return values
        } catch {
            if Self.lostLibraryAccess(error) {
                forgetFacetValues()
                return []
            }
            guard Self.isTransientFailure(error) else {
                // この列だけの失敗（応答が大きすぎるなど）かもしれないので、ほかの列には触らない。
                lastFacetValues[columnSQL] = nil
                return []
            }
            guard let last = lastFacetValues[columnSQL], last.condition == condition else { return [] }
            return last.values
        }
    }

    /// 前の内容（列の値・詳細）を出し続けてよい、一時的な失敗か。
    /// 知らない失敗は false（施錠・権限なしの後に前の内容を見せない）。
    private static func isTransientFailure(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        switch error as? RemoteClientError {
        case .offline, .timeout, .server, .limited, .cancelled: return true
        default: return false
        }
    }

    /// 列の値を取ったときの条件（列そのものは含まない）。
    private struct FacetCondition: Equatable {
        let scope: String?
        let scopeId: Int64?
        let recentDays: Int?
        let filter: FilterState
        let upper: [[String]]
        let query: String?
    }
    /// 列ごとに、最後に取れた値とその条件を 1 つだけ覚える。
    @ObservationIgnored private var lastFacetValues: [String: (condition: FacetCondition, values: [String])] = [:]
    /// `lastFacetValues` を捨てるたびに進む。捨てる前に出した要求の値を見分ける。
    @ObservationIgnored private var facetValuesGeneration = 0

    /// 覚えた列の値を、全部の列で捨てる。
    private func forgetFacetValues() {
        lastFacetValues = [:]
        facetValuesGeneration &+= 1
    }

    /// ほかの端末の編集をまとめて反映した回数。`facetRefreshKey` に入れて、列ブラウザの値を取り直させる。
    private(set) var facetLiveVersion = 0

    /// 共有ファセット pane の refreshKey。
    var facetRefreshKey: String {
        let s = browserPaneState
        let f = FacetRefreshKey.filterPart(filterState)
        return "\(s.fields.map { $0?.sqlColumn ?? "" }.joined(separator: ","))|\(s.selections.map { $0 ?? "" }.joined(separator: ","))|\(acceptedSearchQuery)|\(f)|\(String(describing: sidebarSelection))|\(facetLiveVersion)"
    }

    /// 共有 DetailPaneView の books（選択本の詳細 → BookRow 単一要素 or 空）。
    func detailBookRows() -> [BookRow] {
        // 4.2c-6a 修正: 複数選択時は選択中の一覧 DTO を BookRow に写して返す。これにより
        // DetailPaneView が複数選択編集パス（onApplyPatchMulti）を発火する（単一 detail だけだと
        // 一括編集が起動せず反映されなかった＝smoke A1/A2 NG の根因）。keywordC は list wire
        // 非対応のため複数選択編集時の現在値表示は nil（適用自体は全フィールド可能）。
        if multiSelection.count >= 2 {
            let rows = books.filter { multiSelection.contains($0.id) }.map { Self.detailRow(from: $0) }
            if !rows.isEmpty { return rows }
        }
        guard let d = detail else { return [] }
        return [Self.mapDetail(d)]
    }

    /// 一覧 DTO → 一括編集用 BookRow（表示可能フィールドを写す）。
    private static func detailRow(from dto: BookListItemDTO) -> BookRow {
        BookRow(
            id: dto.id, title: dto.title, author: dto.author, genre: dto.genre, path: nil,
            dateAdded: dto.dateAdded, playDate: dto.lastReadAt, bookType: dto.bookType, fileType: 0,
            pages: dto.pages, rating: dto.rating, unseen: dto.unseen,
            keywordA: dto.keywordA, keywordB: dto.keywordB, keywordC: dto.keywordC, neta: dto.neta,
            memo: dto.memo, series: dto.series, volume: dto.volume,
            coverImageName: nil, coverCropRect: nil, pageDirection: nil,
            contentHash: nil, fileSize: nil, fileMtime: nil)
    }

    private static func mapDetail(_ d: BookDetailDTO) -> BookRow {
        let dir: PageDirection? = d.pageDirection == "rtl" ? .rightToLeft : (d.pageDirection == "ltr" ? .leftToRight : nil)
        return BookRow(
            id: d.id, title: d.title, author: d.author, genre: d.genre, path: d.path,
            dateAdded: d.dateAdded, playDate: d.playDate, bookType: d.bookType, fileType: d.fileType,
            pages: d.pages, rating: d.rating, unseen: d.unseen, keywordA: d.keywordA, keywordB: d.keywordB,
            keywordC: d.keywordC, neta: d.neta, memo: d.memo, series: d.series, volume: d.volume,
            coverImageName: d.coverImageName,
            coverCropRect: BookRow.decodeCoverCropRect(json: d.coverCropRectJSON),
            pageDirection: dir, contentHash: nil, fileSize: nil, fileMtime: nil)
    }

    /// 共有 DetailPaneView の coverImage 注入用。
    func coverImage(_ bookID: Int) async -> NSImage? {
        // actor 境界を越える fetch クロージャが MainActor 隔離の self を捕捉しないよう、
        // 必要な値（Sendable）をローカルにコピーしてから渡す（cover(bookID:) と同じ方針）。
        let client = self.client
        let uuid = self.libraryUUID
        let token = self.libraryToken
        let version = coverVersionByID[bookID]   // G4c: 版鍵
        let key = RemoteCoverCache.Key(libraryUUID: uuid, bookID: bookID, maxWidth: 600, version: version)
        let data = try? await coverCache.data(for: key) {
            try await client.coverData(libraryUUID: uuid, bookID: bookID, maxw: 600, libraryToken: token)
        }
        return data.flatMap { NSImage(data: $0) }
    }

    // MARK: - Viewer

    /// 指定 bookID を開く。読み込み済み一覧に無ければ detail を取得して合成 DTO で開く（⌘⇧O resume 用）。
    func openBookByID(_ id: Int, resumeDirect: Bool) async {
        if let dto = books.first(where: { $0.id == id }) {
            openViewer(book: dto, resumeDirect: resumeDirect)
            return
        }
        // G25d: `try?` で潰すと施錠ゲートの 403（＝トークン失効）を拾えず、利用者は
        // 「本を開けませんでした」だけ見て再認証できない。エラー種別を見て失効を処理する。
        // G74 Task 3b: 取り消し（巻送りの開き直しも通る）は何も出さない（「操作が中断されました」の帯にしない）。
        let d: BookDetailDTO
        do {
            d = try await client.bookDetail(libraryUUID: libraryUUID, bookID: id, libraryToken: libraryToken)
        } catch let error where Cancellation.isCancellation(error) || Task.isCancelled {
            Self.openLog.debug("openBookByID: cancelled bookID=\(id, privacy: .public)")
            return
        } catch let e as RemoteClientError {
            presentRemoteError(e)
            return
        } catch {
            errorText = String(localized: "本を開けませんでした")
            return
        }
        // 詳細が取り消しと同時に届いても開かない（後から窓・外部ビューアを開かない）。
        if Task.isCancelled { return }
        // G16 C2: filename を渡さないと openViewer 冒頭の V3 未対応形式チェックが素通りする
        // （filename == nil は「旧サーバ・未取得」として扱われ判定がスキップされるため）。
        // ⌘⇧O 経由で未ロードの本を resume するときも、ロード済み一覧から開く経路と同じ
        // ガードを効かせるため bookDetail から取得した filename をそのまま渡す。
        let dto = BookListItemDTO(
            id: d.id, title: d.title, author: d.author, series: d.series, volume: d.volume,
            rating: d.rating, unseen: d.unseen, bookType: d.bookType, pages: d.pages,
            lastPage: d.lastPage, lastReadAt: nil, dateAdded: d.dateAdded, hasCover: false, coverVersion: nil,
            filename: d.filename)
        openViewer(book: dto, resumeDirect: resumeDirect)
    }

    /// リモート本を内蔵ビューアで開く。BookContent は RemoteBookContent。
    func openViewer(book: BookListItemDTO, resumeDirect: Bool = false) {
        // G54-S3e fix round 1（レビュー Important）: 関数の先頭・どの早期 return よりも前に、この本の
        // 預かりを消費して片付ける。`beginOpen` が false（前面化／開き中を無視）を返しても、この
        // openViewer 呼び出しは「この本を 1 回引き受けた」ことに変わりないので、後から来る無関係な
        // open が maxAge 内の古い manifest を拾わないようにする（以前は Task の中・分岐の奥でしか
        // take しておらず、早期 return の経路では預かりが残ったまま次の呼び出しへ持ち越されていた）。
        let handedManifest = manifestHandoff.take(id: book.id)
        // 直前の失敗バナー（「本を開けませんでした」等）をクリアする。これが無いと、紐付けの
        // 切れた本で失敗した後に別の本を正常に開いても警告が残り続ける（smoke 4.2b-4 指摘）。
        errorText = nil
        // G15 V3: 内蔵ビューア非対応の形式は開く前にカテゴリ別メッセージで弾く（filename 欠落の旧サーバは従来動作）。
        if let name = book.filename {
            // G48-3: EPUB はここでは弾かず、manifest の format で振り分ける（下）。
            switch BookCategory.builtInViewerSupport(filename: name) {
            case .supported: break
            case .unsupportedVideo:
                errorText = String(localized: "動画はリモートビューアでは再生できません。")
                return
            case .unsupportedDocument:
                errorText = String(localized: "この形式（EPUB・テキストなど）はリモートビューアでは開けません。")
                return
            }
        }
        // G60: 「StackNest と読書位置を同期する」が ON で、画像を外部ビューアで開く設定なら、
        // ページで読む本は参照ファイルで外部ビューアへ渡す（判定の続きは manifest を見てから）。
        if ExternalViewerSyncRouting.remoteMayOpenByReference(
            filename: book.filename,
            useBuiltInImageViewer: viewerSettings.useBuiltInImageViewer,
            syncEnabled: viewerSettings.syncsReadingPositionWithExternalViewer) {
            // この本の内蔵窓が既にあれば従来どおり前面化するだけ（外部ビューアを二重に開かない）。
            let identity = ViewerIdentity.remote(serverID: serverID.uuidString, libraryUUID: libraryUUID, bookID: book.id)
            if ViewerWindowRegistry.shared.frontIfPresent(identity) { return }
            Task { await self.openByReference(book: book, resumeDirect: resumeDirect, handedManifest: handedManifest) }
            return
        }
        openInBuiltInViewer(book: book, resumeDirect: resumeDirect, handedManifest: handedManifest)
    }

    /// リモート本を内蔵ビューアで開く本体（G60 で `openViewer` から分けた。中身は従来のまま）。
    /// 失敗バナーの消去と動画・テキストの弾きは `openViewer` の入口で済んでいる。
    private func openInBuiltInViewer(book: BookListItemDTO, resumeDirect: Bool, handedManifest: ManifestDTO?) {
        if let override = builtInOpenOverride { override(book, handedManifest); return }
        // G15 V1: dedup 登録。既存窓があれば前面化して抜け、開き中なら無視して抜ける。
        let identity = ViewerIdentity.remote(serverID: serverID.uuidString, libraryUUID: libraryUUID, bookID: book.id)
        guard ViewerWindowRegistry.shared.beginOpen(identity) else { return }
        // Phase 4.2c-2: 「最後に開いた本」を記録する（リモート）。
        viewerHandoff.recordLastRead(.remote(
            serverID: serverID, serverURL: client.baseURL.absoluteString,
            libraryUUID: libraryUUID, libraryName: libraryName,
            bookID: book.id, title: book.title, locked: locked))
        // 4.2c-3 (自由記載#1): DL 済みの本はローカルファイルから読む（ページ画像の
        // ネットワーク取得を避け負荷削減）。進捗はサーバへ POST 継続、多段巻送りの次巻は
        // 従来どおりリモート解決（簡易実装）。ローカルが壊れている等は失敗時にリモートへフォールバック。
        let downloaded = offlineStore.all().first {
            $0.serverID == serverID && $0.libraryUUID == libraryUUID && $0.detail.id == book.id
        }
        // オフライン判定と offline BookContent の合成はネットワーク非依存なので同期のまま決めておく
        // （既存構造を維持。version 取得（非同期）だけを Task 側に委ねる — 後述）。
        let offline: (row: BookRow, content: BookContent)? = downloaded.flatMap { dl in
            let row = offlineBookRow(dl, fileURL: offlineStore.fileURL(for: dl))
            return (try? BookContentFactory.make(for: row)).map { (row, $0) }
        }
        Task { @MainActor in
            await self.runBuiltInOpen(book: book, identity: identity, resumeDirect: resumeDirect,
                                      handedManifest: handedManifest, downloaded: downloaded, offline: offline)
        }
    }

    /// `openInBuiltInViewer` の Task の中身（G74 Task 2 で切り出した。試験が自前の Task で包んで取り消すため）。
    /// 呼ぶ前に `ViewerWindowRegistry.shared.beginOpen(identity)` が済んでいること。`offline` は DL 済みのコピーから
    /// 組んだ行と content（組めなければ nil ＝リモートから読む）。
    func runBuiltInOpen(book: BookListItemDTO, identity: ViewerIdentity, resumeDirect: Bool,
                        handedManifest: ManifestDTO?, downloaded: DownloadedBook?,
                        offline: (row: BookRow, content: BookContent)?) async {
        let readingOffline = offline != nil
        let offlineRow = offline?.row
        let offlineContent = offline?.content
        // G3a: 可視保護用に、リモート閲覧時の RemoteBookContent を静的型のまま保持する
        // （content は BookContent 抽象のため。オフライン読み出し時は nil）。
        let content: BookContent
        let row: BookRow
        let sourceLabel: String
        var remoteContent: RemoteBookContent?
        // リモートでは per-book の永続見開き状態（spread/coverOffset）を持たないため、グローバル既定で開く。
        // G17 T6b: ページ単位の単頁/見開き override はサーバの book_page_layout が正なので、
        // manifest から取得して反映する（オフライン読み出し時はネットワーク回避のため取得しない
        // — offline detail に direction を使う既存の分岐と同じ方針。取得失敗時も best-effort で [:]）。
        // G4d 層2: この manifest 取得で version（etag）も同時に得て RemoteBookContent へ注入する
        // （content は必ずここで一度だけ構築＝以前のように後から差し替える必要がない）。
        // manifest 取得に失敗した場合は版なしのまま（既存のページキャッシュ後方互換フォールバック）。
        var remoteOverrides: [Int: PageLayoutOverride] = [:]
        // G26: 破損（打ち切り読み）注意文。ここで content と一緒に確定させ、ビューアには値として
        // 渡す（ビューア側で遅延取得すると永続化ゲートに間に合わない — `TruncatedReadPolicy` 参照）。
        var damageNote: String?
        // G48-3 最終レビュー C2: DL 済みの `.epub` は BookContentFactory が同期で成功するため
        // オフライン近道に入るが、テキスト EPUB はページ経路では開けない（pageCount が throw）。
        // 画像本かどうかをここで判定し、テキストなら DL 済みファイルをそのまま Washi で開く
        // （位置の初期値だけ manifest から取る。取れなければ先頭）。
        // G54-S3e（spec §2.2）: 画像本と判定した handle は捨てずに content に使う（遅延の content にもう一度開かせない）。
        var imageBook: (any EPUBImageBookReading)?
        if readingOffline, let dl = downloaded,
           (book.filename ?? "").lowercased().hasSuffix(".epub"),
           let reader = EPUBAdapter.reader {
            let localURL = self.offlineStore.fileURL(for: dl)
            guard let handle = try? await reader.openImageBook(url: localURL) else {
                if self.cancelledOpen(identity, book.id) { return }
                // 手元のコピーで開けるので、混雑でも待って取り直さず、断られても先頭から開く。
                let m: ManifestDTO?
                if let handedManifest {
                    m = handedManifest
                } else {
                    m = try? await self.client.manifest(libraryUUID: self.libraryUUID, bookID: book.id,
                                                        libraryToken: self.libraryToken)
                }
                // G74 Task 3b: manifest は `try?` で取るので、取り消しは戻った後に見る。
                if self.cancelledOpen(identity, book.id) { return }
                // G54-S3e: manifest が取れなければ先頭から開くが、利用者が動くまでサーバへ保存しない。
                await self.openRemoteEPUBReader(book: book, identity: identity, initial: m?.epubLocator, version: m?.etag,
                                                localFile: localURL, resumeDirect: resumeDirect,
                                                holdPersistUntilMoved: m == nil)
                return
            }
            // G74 最終レビュー: 判定が取り消しに気づかずに遅れて成功しても、その後は進まない。
            if self.cancelledOpen(identity, book.id) { return }
            imageBook = handle
        }
        if readingOffline, let offlineContent, let offlineRow {
            content = SiblingVolumeKind.content(reusing: imageBook, orMake: { offlineContent })
            row = offlineRow
            sourceLabel = String(localized: "オフライン")
            damageNote = await offlineContent.damageNote
            if self.cancelledOpen(identity, book.id) { return }
        } else {
            // G26 Codex Important #3: manifest は **1 回**取り、pageCount / damageNote /
            // override / etag をその 1 レスポンスから束で受け取る（`RemoteBookSnapshot`）。
            // 以前は damageNote 用と pageCount 用で別リクエストになっており、damageNote 側だけ
            // 落ちると「破損していない本」として開いて位置を書き戻していた。
            // 取れなかったときは**開かない** — 「破損していないことにして開く」は
            // まさに守ろうとしている読書位置を壊す側の失敗なので、fail safe に倒す。
            // G54-S3e: 巻送りの判定で取ったばかりの manifest があればそれを使う（2 回目だけ落ちて窓を失わない）。
            let fetchedManifest = await self.manifestForOpening(bookID: book.id, handed: handedManifest)
            // G74 Task 3b: 取り消しは「本を開けませんでした」にしない（取り消しも失敗として戻るので、戻った後に見る）。
            if self.cancelledOpen(identity, book.id) { return }
            let m: ManifestDTO
            switch fetchedManifest {
            case .fetched(let manifest):
                m = manifest
            case .refused(let e):
                self.presentRemoteError(e)
                ViewerWindowRegistry.shared.cancelOpen(identity)
                return
            case .unavailable:
                self.errorText = String(localized: "本を開けませんでした")
                ViewerWindowRegistry.shared.cancelOpen(identity)
                return
            }
            // G48-3: テキスト EPUB は /file → Washi の窓。画像本 EPUB は従来のページ経路。
            if RemoteEPUBRouting.route(filename: book.filename, manifestFormat: m.format) == .textEPUB {
                await self.openRemoteEPUBReader(book: book, identity: identity, initial: m.epubLocator, version: m.etag,
                                                localFile: downloaded.map { self.offlineStore.fileURL(for: $0) }, resumeDirect: resumeDirect)
                return
            }
            remoteOverrides = Self.decodePageOverrides(m.pageOverrides)
            damageNote = m.damageNote
            let made = RemoteBookContent(
                client: self.client, serverID: self.serverID, libraryUUID: self.libraryUUID, bookID: book.id,
                libraryToken: self.libraryToken, maxWidth: RemoteViewerPage.maxWidth,
                snapshot: RemoteBookSnapshot(manifest: m))
            content = made
            remoteContent = made
            row = Self.makeBookRow(from: book)
            sourceLabel = String(localized: "リモート")
        }
        let pageCount: Int
        do {
            pageCount = try await content.pageCount
        } catch {
            if self.cancelledOpen(identity, book.id, force: Cancellation.isCancellation(error)) { return }
            self.errorText = String(localized: "本を開けませんでした")
            ViewerWindowRegistry.shared.cancelOpen(identity)
            return
        }
        // G74 最終レビュー: 取り消された読み手は 0 ページを返しうる。「本を開けませんでした（0ページ）」にしない。
        if self.cancelledOpen(identity, book.id) { return }
        guard pageCount > 0 else {
            self.errorText = String(localized: "本を開けませんでした（0ページ）")
            ViewerWindowRegistry.shared.cancelOpen(identity)
            return
        }
        // 一覧 DTO には pageDirection が無く、lastPage は古いことがあるので、サーバの本詳細を先に引く（下の向きにも使う）。
        // オフライン読み出し時は引かない（offline detail の row.pageDirection と一覧の位置を使う）。
        let serverDetail: BookDetailDTO? = readingOffline ? nil : try? await self.client.bookDetail(
            libraryUUID: self.libraryUUID, bookID: book.id, libraryToken: self.libraryToken)
        // G74 最終レビュー: 本詳細（`try?`）の間に取り消されたら、位置を書き込まない。手元のコピーで開くときの
        // 書き込みは待たない別の Task なので、下の確かめより前に見ないと取り消した後にも出てしまう。
        if self.cancelledOpen(identity, book.id) { return }
        // 4.2c-5: DL済みは offline の lastPage も考慮し max で続きを解決（前進読み前提）。
        // G60（Codex P1）: サーバの位置は引き直した本詳細の値（外部ビューアの書き戻しは一覧に届かない）。
        let resolvedLastPage = resolveResumePage(
            server: Self.currentServerLastPage(detail: serverDetail, listed: book.lastPage),
            offline: downloaded?.lastPage)
        // G3b: 起動時保護は controller の初回 recomputePrefetch()→reportActiveWindow が担う
        // （旧 setProtected 呼び出しは Task 2 で owner 必須になったため削除）。
        // 開いた時点で既読をサーバ確定（/progress は R でも許可）。offline 先行時にサーバを
        // 巻き戻さないよう、解決後ページで POST する。
        // Codex P2（3 回目・外部ビューアの道と同じ）: 書き終えてから窓を開く（開いた後のページ送りの書き込みを、
        // 遅れて届いたこの書き込みが巻き戻さないように）。ただしダウンロード済みのコピーで開くときは待たない
        // （Codex P2・4 回目: サーバに届かないと、書き込みの時間切れまで手元の本の窓が開かない）。
        if readingOffline {
            Task { try? await self.client.postProgress(libraryUUID: self.libraryUUID, bookID: book.id, page: resolvedLastPage, libraryToken: self.libraryToken) }
        } else {
            _ = try? await self.client.postProgress(libraryUUID: self.libraryUUID, bookID: book.id, page: resolvedLastPage, libraryToken: self.libraryToken)
        }
        // G74 Task 3b: 本詳細・位置の書き込み（どちらも `try?`）の間に取り消されたら、窓を作らない。
        // ここから `present()` までに await は無いので、この 1 か所で後から窓が開くことはない。
        if self.cancelledOpen(identity, book.id) { return }
        // 窓を開くところまで来たので、一覧を既読にする（ローカルの「開いたら既読」に合わせる）。開けなかった本・取り消した本の値は変えない。
        // G35b: **`lastReadAt` も一緒に更新する。** `unseen` だけだと「読んだ日」列が一覧の再取得まで古いまま残る。
        markOpenedBookRead(book.id)
        if let override = viewerWindowOverride { override(nil); return }
        let initialState = ResolvedViewerState(
            spreadEnabled: ViewerSettings.shared.spreadByDefault,
            coverOffset: true,
            lastPage: resolvedLastPage,
            overrides: remoteOverrides
        )
        // 一覧 DTO には pageDirection が無いため、サーバの本詳細から実際の読む方向を取得する。
        // これが無いと、方向を変更してもビューアを開き直すたびにグローバル既定へ戻る（smoke G3）。
        // オフライン読み出し時は offline detail（row.pageDirection）を使い、無駄なネットワーク取得を避ける。
        let serverDir: PageDirection?
        if readingOffline {
            serverDir = row.pageDirection
        } else {
            serverDir = serverDetail.flatMap { d in
                d.pageDirection == "rtl" ? .rightToLeft
                    : (d.pageDirection == "ltr" ? .leftToRight : nil)
            }
        }
        let options = ViewerOptions(
            pageDirection: serverDir ?? row.pageDirection ?? ViewerSettings.shared.pageDirection,
            endOfBookBehavior: ViewerSettings.shared.endOfBookBehavior
        )
        let controller = ViewerWindowController(
            content: content,
            book: row,
            pageCount: pageCount,
            options: options,
            initialState: initialState,
            loadNextVolume: { [weak self] cur in
                await self?.resolveRemoteVolume(after: cur.id, direction: "next")
            },
            loadPrevVolume: { [weak self] cur in
                await self?.resolveRemoteVolume(after: cur.id, direction: "prev")
            },
            // 進捗をリモートサーバへ POST する（ローカル DB 書き込みの代替）。
            // G26 Codex Important #1: 第 5 引数（resume シートで「最初から」を選んだか）は
            // **必ず** サーバへ転送する。サーバ側 `/progress` は保存済み位置を自分で読んで
            // 打ち切りゲートを掛けるので、これを伝えないと破損本の「最初から」が握り潰される
            // （ローカルでは controller が storedLastPage=0 にして通していた意思表示）。
            persistState: { [weak self] (b, lastPage, _, _, restart) in
                guard let self else { return }
                // Phase 4.2c-2: 巻スワップ後も「最後に開いた本」を現在の巻に更新する（リモート）。
                LastReadTracker.shared.record(.remote(
                    serverID: self.serverID, serverURL: self.client.baseURL.absoluteString,
                    libraryUUID: self.libraryUUID, libraryName: self.libraryName,
                    bookID: b.id, title: b.title, locked: self.locked))
                Task {
                    try? await self.client.postProgress(
                        libraryUUID: self.libraryUUID, bookID: b.id,
                        page: lastPage, restart: restart, libraryToken: self.libraryToken)
                }
                // 4.2c-5: DL済み(オフライン読み出し)はオフラインストアの lastPage も更新し、
                // オフラインビューアと続きを一致させる。未DLはエントリが無く no-op。
                if readingOffline {
                    self.offlineStore.updateLastPage(
                        serverID: self.serverID, libraryUUID: self.libraryUUID,
                        bookID: b.id, page: lastPage)
                }
                // v4 修正: メモリ上の一覧 DTO の lastPage も更新する。これをしないと
                // 一覧を再取得するまで stale な lastPage で開いてしまい、リモートで
                // 開き直すと毎回元のページに戻る（サーバには POST 済でも一覧側が古い）。
                // Phase 4.2c-2 (Bug 2): スワップした巻の unseen マーカーも消す。
                if let i = self.books.firstIndex(where: { $0.id == b.id }) {
                    self.books[i] = self.books[i].withLastPage(lastPage).withUnseen(false).withLastReadAt(Date())
                }
            },
            // G17 T6b: ページレイアウト override をサーバへ POST する（fire-and-forget・
            // postProgress と同じパターン。オフライン読み出し中でも book id はサーバ側と共通なので
            // 常に送る — 次回オンラインで開いたときに manifest 経由で反映される）。
            persistPageOverride: { [weak self] (b, page, mode) in
                guard let self else { return }
                Task {
                    try? await self.client.setPageOverride(
                        libraryUUID: self.libraryUUID, bookID: b.id, page: page, mode: mode,
                        libraryToken: self.libraryToken)
                }
            },
            suppressResumeDialog: resumeDirect,
            sourceLabel: sourceLabel,
            damageNote: damageNote
        )
        // G16 C1 fix: onClose は controller 生成後に [weak controller] で設定する
        // （init 引数の時点では自身の identity をまだ束縛できないため controller を渡せない）。
        // unregister(controller:) は現在のキー（reidentify 後でも常に最新）を逆引きして
        // 除去するので、巻スワップ後に閉じても registry entry が residual リークしない。
        controller.onClose = { [weak controller] in
            guard let controller else { return }
            ViewerWindowRegistry.shared.unregister(controller: controller)
        }
        // G3b: リモート閲覧では RemotePrefetchContext を注入し、可視ページの保護を
        // ページ移動に追従させる（各 controller が別 owner=union 保護）。
        if remoteContent != nil {
            let owner = ObjectIdentifier(controller)
            let sID = serverID, luid = libraryUUID
            // 保護更新を発行順に直列化（fire-and-forget の到達順不定を排除・I2）。
            // 更新は MainActor（recompute/close）からのみ発行されるため @unchecked Sendable で安全。
            let chain = ProtectionChain()
            controller.remotePrefetch = RemotePrefetchContext(
                reportActiveWindow: { pages, bid, version in
                    // bid はビューアが現在 content から渡す（巻スワップ追従・C1）。オフライン巻なら nil→no-op。
                    // G4d 層2: version も同じく現在の content(RemoteBookContent) から渡され、実際の
                    // ページキャッシュキー（RemoteBookContent.imageData(at:) が組む Key）と一致させる。
                    // ここで版を省くと、page キーが manifest.etag で版付けされている以上 setProtected の
                    // キーが決して一致せず、可視保護が常に空振りしてしまう。
                    guard let bid else { return }
                    let keys = Set(pages.map {
                        RemotePageCache.Key(serverID: sID, libraryUUID: luid, bookID: bid, kind: .page, page: $0, maxw: RemoteViewerPage.maxWidth, version: version)
                    })
                    let prev = chain.task
                    chain.task = Task { await prev?.value; await RemotePageCache.shared.setProtected(keys, owner: owner) }
                },
                clearProtection: {
                    let prev = chain.task
                    chain.task = Task { await prev?.value; await RemotePageCache.shared.clearProtected(owner: owner) }
                },
                tier3Enabled: { RemoteCacheSettings.wholeBookPrefetch() },
                cachedPages: { bid, version in
                    // レビュー Important1 fix: version を透過して RemotePageCache.cachedPages に渡す
                    // （版を無視すると relink 直後の旧版行を「キャッシュ済み」と数えて HUD が過大申告する）。
                    await RemotePageCache.shared.cachedPages(serverID: sID, libraryUUID: luid, bookID: bid, maxw: RemoteViewerPage.maxWidth, version: version)
                }
            )
        }
        // G16 C1: 巻送りで bookID が変わったら registry の identity を追従させる
        // （serverID/libraryUUID はライブラリ内で不変・DL 済みへ切り替わっても identity は
        // `.remote` のまま＝C3 で統一済み）。
        // G26 fix round 2: pageCount 引数はローカル DB を持たないリモート経路では使わない
        // （pages 収束はローカル database を持つ AppState 側のみ・onBookSwapped 参照）。
        controller.onBookSwapped = { [weak self, weak controller] newBook, _, _ in
            guard let self, let controller else { return }
            let newIdentity = ViewerIdentity.remote(
                serverID: self.serverID.uuidString, libraryUUID: self.libraryUUID, bookID: newBook.id)
            ViewerWindowRegistry.shared.reidentify(to: newIdentity, controller: controller)
            // G35b: 巻送りで開いた瞬間に一覧を既読化する（ローカルは G34b で同じ）。
            // これが無いと、その巻を読んでいる間ずっと一覧では未読のまま見える
            // （`persistState` は「その巻を離れるとき」にしか走らないため）。
            // サーバへの通知は増やさない ―― `postProgress` は `persistState` が担当し、
            // ここで足すと巻送りのたびに往復が増える。
            self.markOpenedBookRead(newBook.id)
        }
        // G54-S3c: 次の巻がテキスト EPUB なら、通常の経路で EPUB の窓を開く（読みかけなら訊く）。
        controller.onOpenInEPUBReader = { [weak self] row in self?.reopenSiblingThroughTheOwner(row) }
        ViewerWindowRegistry.shared.finishOpen(identity, controller: controller)
        controller.onSetBookPageDirection = { [weak self] id, dir in
            Task { await self?.setRemoteDirection(bookID: id, direction: dir) }
        }
        controller.present()
    }

    /// G74 Task 3b: 内蔵ビューアで開く途中で取り消されていたら（`force` なら取り消しと分かっている）、「開き中」を外して
    /// true を返す（呼び手は何も出さずに return する）。外さないと、その本はアプリを起動し直すまで開けない。
    private func cancelledOpen(_ identity: ViewerIdentity, _ bookID: Int, force: Bool = false) -> Bool {
        guard force || Task.isCancelled else { return false }
        ViewerWindowRegistry.shared.cancelOpen(identity)
        Self.openLog.debug("runBuiltInOpen: cancelled bookID=\(bookID, privacy: .public)")
        return true
    }

    /// G60（Codex P2・5 回目）: ダウンロード済みのコピーがある本で、外部ビューアへ渡す前の manifest を待つ上限。
    static let downloadedManifestWait: Duration = .seconds(2)
    /// G74 Task 3b: 上の待ちの上限（試験は短くして時間切れを、長くして取り消しを確かめる。本番は既定の 2 秒のまま）。
    @ObservationIgnored var downloadedManifestWaitLimit: Duration = RemoteLibraryState.downloadedManifestWait

    /// 期限までに返らなければ nil（作業は取り消す）。
    nonisolated static func value<T: Sendable>(within limit: Duration,
                                             _ operation: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// G60（Codex P1）: 開くときのサーバの位置。引き直した本詳細があればその値（未読なら nil）、取れなければ一覧の値。
    /// 外部ビューアが書き戻した位置（PATCH /progress）は SSE で届かないので、一覧の `lastPage` は古いことがある。
    static func currentServerLastPage(detail: BookDetailDTO?, listed: Int?) -> Int? {
        guard let detail else { return listed }
        return detail.lastPage
    }

    /// G60: 同期 ON のリモートの本。manifest を見てページで読む本なら、サーバに本専用トークンを出して
    /// もらい、参照ファイルで外部ビューアへ渡す。ページで読む本でなければ／使える外部ビューアが無ければ／
    /// 失敗したら内蔵ビューア。
    ///
    /// 参照ファイルの経路は `ViewerWindowRegistry` を通さない（外部ビューアの窓は StackNest が持たない）。
    /// 素早く 2 回開くとトークンを 2 枚出してビューアを 2 回起動するが、古い方は期限まで（または発行数の上限で
    /// 古いものから消えるまで）有効なだけで害は無いので許容する（計画レビュー M-4）。
    func openByReference(book: BookListItemDTO, resumeDirect: Bool, handedManifest: ManifestDTO?) async {
        // 続きのページは内蔵と同じ解決（ダウンロード済みの本をオフラインで先へ読んでいても、サーバを巻き戻さない）。
        // ダウンロード済みのコピーがあるかもここで見る（下の manifest の待ちに使う）。
        let offlineLastPage: Int?
        let hasDownloadedCopy: Bool
        if let override = offlineLastPageOverride {
            offlineLastPage = override(book.id)
            hasDownloadedCopy = offlineLastPage != nil
        } else {
            let downloaded = offlineStore.all().first {
                $0.serverID == self.serverID && $0.libraryUUID == self.libraryUUID && $0.detail.id == book.id
            }
            offlineLastPage = downloaded?.lastPage
            hasDownloadedCopy = downloaded != nil
        }
        // Codex P2（5 回目）: ダウンロード済みのコピーがある本は、サーバにつながらないとき manifest の時間切れ（10 秒）まで
        // 待たせない。短い期限で見切り、取れなければ内蔵ビューアで手元のコピーを開く（内蔵はダウンロード済みの本を開くとき
        // ネットワークを待たない）。
        let fetched: ManifestDTO?
        var refusal: RemoteClientError?
        if hasDownloadedCopy, handedManifest == nil {
            fetched = await Self.value(within: downloadedManifestWaitLimit) {
                [client = self.client, libraryUUID = self.libraryUUID, libraryToken = self.libraryToken, bookID = book.id] in
                try? await client.manifest(libraryUUID: libraryUUID, bookID: bookID, libraryToken: libraryToken)
            }
        } else {
            switch await manifestForOpening(bookID: book.id, handed: handedManifest) {
            case .fetched(let manifest): fetched = manifest
            case .refused(let e): fetched = nil; refusal = e
            case .unavailable: fetched = nil
            }
        }
        // G74 Task 3b: 利用者の取り消しは、内蔵ビューアへ倒さず何もしない。見るのは**外側の** `Task.isCancelled` だけ
        // （上の 2 秒の見切りは内側を取り消して nil を返すが、それは時間切れ＝今までどおり内蔵で手元のコピーを開く）。
        // この道は `beginOpen` を通らないので `cancelOpen` は呼ばない（同じ本を内蔵で開いている途中の登録を外さない）。
        if Task.isCancelled {
            Self.openLog.debug("openByReference: cancelled while fetching the manifest bookID=\(book.id, privacy: .public)")
            return
        }
        if let refusal {
            // 内蔵へ倒しても同じ拒否に当たるだけなので、何も開かずに理由を出す（施錠なら解錠のフォームへ戻す）。
            presentRemoteError(refusal)
            return
        }
        guard let manifest = fetched else {
            // manifest が取れない。ダウンロード済みの本はローカルのコピーで開けるので、内蔵の経路に任せる
            // （開けないときの理由の表示も内蔵の経路が担う）。
            openInBuiltInViewer(book: book, resumeDirect: resumeDirect, handedManifest: nil)
            return
        }
        guard ExternalViewerSyncRouting.remoteOpensByReference(
            filename: book.filename, manifest: manifest,
            useBuiltInImageViewer: viewerSettings.useBuiltInImageViewer,
            syncEnabled: viewerSettings.syncsReadingPositionWithExternalViewer),
            // 使える外部ビューア（StackNestViewerSupport を宣言したもの）が無いなら、トークンを出さずに黙って内蔵で開く。
            // 種類は manifest の format から決める（フォルダの本の filename には拡張子が無い）。
            let viewer = HelperLauncher.referenceViewer(
                category: HelperLauncher.referenceCategory(manifestFormat: manifest.format),
                settings: viewerSettings) else {
            openInBuiltInViewer(book: book, resumeDirect: resumeDirect, handedManifest: manifest)
            return
        }
        let client = self.client
        let libraryUUID = self.libraryUUID
        let libraryToken = self.libraryToken
        // Codex P1: 外部ビューアが書き戻した位置（PATCH /progress）は SSE で届かず、一覧の `lastPage` は古いことがある。
        // 古い位置で渡すと開く位置が戻り、渡した後の `postProgress` がサーバの新しい位置を巻き戻す。渡す前にサーバの
        // 今の位置を引き直す（取れなければ一覧の値）。
        let detail = try? await client.bookDetail(libraryUUID: libraryUUID, bookID: book.id, libraryToken: libraryToken)
        // G74 Task 3b: 取り消されたら、位置を書かず外部ビューアへ渡さない。
        if Task.isCancelled {
            Self.openLog.debug("openByReference: cancelled before the handoff bookID=\(book.id, privacy: .public)")
            return
        }
        let resumePage = StackNestBookReference.clampedStartPage(
            resolveResumePage(server: Self.currentServerLastPage(detail: detail, listed: book.lastPage),
                              offline: offlineLastPage),
            pageCount: manifest.pageCount)
        // 開いた時点で既読にし、開く位置をサーバへ書く（内蔵と同じ。offline 先行時にサーバを巻き戻さないよう解決後の
        // ページで書く）。Codex P2（3 回目）: 書き終えてから渡す。渡した後に書くと、ビューアが先に書いた新しい位置を、
        // 遅れて届いたこの書き込みが巻き戻しうる。渡せなかったとき（内蔵へ倒す・施錠）に書いていても、同じ位置か断られるだけ。
        _ = try? await client.postProgress(libraryUUID: libraryUUID, bookID: book.id, page: resumePage, libraryToken: libraryToken)
        if Task.isCancelled {
            Self.openLog.debug("openByReference: cancelled before the handoff bookID=\(book.id, privacy: .public)")
            return
        }
        // この 1 冊の受け渡しの印（「読み込んでいません」のお知らせと、その確かめ直しを結ぶ）。
        let handoff = UUID()
        let failure = await viewerHandoff.openRemote(
            book: book, manifest: manifest, viewer: viewer, serverID: serverID, serverBase: client.baseURL,
            libraryUUID: libraryUUID, startPage: resumePage, settings: viewerSettings,
            issue: { try await client.viewerToken(libraryUUID: libraryUUID, bookID: book.id, libraryToken: libraryToken) },
            fetchStatus: { try await client.viewerTokenStatus(tokenID: $0) },
            onNotUsed: { [weak self] name in
                self?.presentViewerDidNotLoad(book: book, resumeDirect: resumeDirect, manifest: manifest, viewerName: name,
                                              handoff: handoff)
            },
            // 後の確認（確かめ直しを含む）で使われたと分かったら、この本のお知らせが出ていれば消す（別の本のお知らせは消さない）。
            onUsed: { [weak self] in self?.viewerLoadedRemoteBook(bookID: book.id) },
            // Task 11: 片付けた（ボタン・×）本と、閉じた画面（解放された状態）のためには確かめ直さない。直接つなぐ形は
            // 閉じるときに取り消す（`cancelViewerUseChecks`）。
            keepsChecking: { [weak self] in self?.keepsCheckingRemoteBook(handoff: handoff) ?? false },
            onCheckStarted: { [weak self] task, cancelsOnClose in
                self?.trackViewerUseCheck(task, cancelsOnClose: cancelsOnClose, handoff: handoff)
            })
        // G74 Task 3b: 鍵を出してもらう途中の取り消しは「鍵を出せなかった」として返る。内蔵へ倒さず、理由の帯も出さない。
        if failure != nil, Task.isCancelled {
            Self.openLog.debug("openByReference: cancelled during the handoff bookID=\(book.id, privacy: .public)")
            return
        }
        if failure == .libraryLocked {
            // 施錠ゲートの 403。他のリモート呼び出しと同じく失効として拾い（解錠フォームへ戻す）、
            // 何も開かない（内蔵へ倒しても同じ拒否に当たるだけ）。
            presentRemoteError(.libraryLocked)
            return
        }
        if let failure {
            openInBuiltInViewer(book: book, resumeDirect: resumeDirect, handedManifest: manifest)
            // 旧サーバ（ルートが無い）は G60 前と同じ挙動なので知らせない。それ以外は理由を出す。
            if failure != .unsupportedByServer {
                errorText = String(localized: "読書位置を同期できなかったため、内蔵ビューアで開きました（\(failure.reason)）")
            }
            return
        }
        // 開いた時点で既読にする（内蔵と同じ。サーバへは渡す前に書いた）。読み進めた位置は外部ビューアが書き戻す。
        markOpenedBookRead(book.id)
        viewerHandoff.recordLastRead(.remote(
            serverID: serverID, serverURL: client.baseURL.absoluteString,
            libraryUUID: libraryUUID, libraryName: libraryName,
            bookID: book.id, title: book.title, locked: locked))
    }

    /// Task 11 修正 1 回目（レビュー I-2）: 枠に出ている「読み込んでいません」のお知らせ（ボタンの id）と、どの受け渡し
    /// （本を 1 冊渡すごとに振る印）の、どの本のものか。後から読まれたと分かったとき、消すのはその本のお知らせが出ている
    /// ときだけ（以前は枠を無条件に消し、別の本のお知らせを消しえた）。同じ本なら受け渡しは問わない（開き直した本が今度は
    /// 読まれた・前の受け渡しの確かめ直しで読まれたと分かった。どちらもその本は読み込まれている）。
    @ObservationIgnored private var shownViewerNotice: (noticeID: UUID, handoff: UUID, bookID: Int)?
    /// 利用者が片付けた（ボタン・×）お知らせの受け渡し。その本の確かめ直し（直接つなぐ形では照会）をやめる。
    /// 確かめ直しが走っている受け渡しだけを載せ、確かめ直しが止まるとき・終わったときに外す（溜めない）。
    @ObservationIgnored private var settledViewerHandoffs: Set<UUID> = []
    /// 確認（確かめ直しを含む）が走っている受け渡し（`trackViewerUseCheck`）。
    @ObservationIgnored private var checkingViewerHandoffs: Set<UUID> = []
    /// 試験用: 片付けた受け渡しの記録の数と、確認が走っている受け渡しの数。
    var settledViewerHandoffCountForTesting: Int { settledViewerHandoffs.count }
    var activeViewerCheckCountForTesting: Int { checkingViewerHandoffs.count }

    /// 受け渡しを片付けた（ボタン・×）。確かめ直しが走っているときだけ記録する（終わった後に記録すると、もう誰も外さない）。
    private func settleViewerHandoff(_ handoff: UUID) {
        if checkingViewerHandoffs.contains(handoff) { settledViewerHandoffs.insert(handoff) }
    }

    /// 「読み込んでいません」の枠を手で閉じる（バナーの ×・ボタンの後）。このお知らせなら、その本の確かめ直しをやめる。
    func closeViewerNotice() {
        if let shown = shownViewerNotice, viewerNotice.notice?.action?.id == shown.noticeID {
            settleViewerHandoff(shown.handoff)
            shownViewerNotice = nil
        }
        viewerNotice.dismiss()
    }

    /// 後の確認で本が読まれたと分かった。出ているのがその本のお知らせなら消す。
    private func viewerLoadedRemoteBook(bookID: Int) {
        guard let shown = shownViewerNotice, shown.bookID == bookID,
              viewerNotice.notice?.action?.id == shown.noticeID else { return }
        viewerNotice.dismiss()
        shownViewerNotice = nil
    }

    /// 確かめ直しを続けてよいか。片付けた受け渡しなら false（記録も外す: その本の確かめ直しはこれで終わる）。
    private func keepsCheckingRemoteBook(handoff: UUID) -> Bool {
        settledViewerHandoffs.remove(handoff) == nil
    }

    /// G60 v3: 外部ビューアが本を読み込まなかった（spec §5.7）。お知らせに従来の開き方（内蔵ビューア）のボタンを付ける。
    private func presentViewerDidNotLoad(book: BookListItemDTO, resumeDirect: Bool, manifest: ManifestDTO,
                                         viewerName: String, handoff: UUID) {
        let action = NoticeAction(title: String(localized: "従来の開き方で開く")) { [weak self] in
            // 押したら片付けたことにする（その本の確かめ直しをやめる。バナーはこの後に閉じる）。
            self?.settleViewerHandoff(handoff)
            // 押されるのは手渡しの何時間も後でありうるので、手渡しの時の manifest は使わず取り直す。
            self?.openInBuiltInViewer(book: book, resumeDirect: resumeDirect, handedManifest: nil)
        }
        shownViewerNotice = (action.id, handoff, book.id)
        viewerNotice.present(Notice(
            kind: .warning,
            text: String(localized: "\(viewerName) が本を読み込んでいません"),
            action: action))
    }

    /// G48-3: リモート書庫のテキスト EPUB。本体を /file から取ってキャッシュし、ローカルと同じ Washi の窓で開く。
    /// 位置はサーバが正（初期値は manifest.epubLocator、書き戻しは POST /epub-progress）。
    /// `version` は manifest.etag（キャッシュの失効に使う）。`localFile` は DL 済みの本体（あればダウンロードしない）。
    /// G54-S3c: reader の用意（`prepareRemoteEPUBReader`）と窓の組み立てを分け、前者を巻送りでも使う。
    @MainActor
    private func openRemoteEPUBReader(book: BookListItemDTO, identity: ViewerIdentity, initial: EPUBLocatorDTO?,
                                      version: String? = nil, localFile: URL? = nil, resumeDirect: Bool = false,
                                      holdPersistUntilMoved: Bool = false) async {
        do {
            let prepared = try await prepareRemoteEPUBReader(book: book, initial: initial, version: version,
                                                             localFile: localFile, holdPersistUntilMoved: holdPersistUntilMoved)
            // 開けると分かったので、一覧を既読にする（画像の本の `runBuiltInOpen` と同じ）。
            markOpenedBookRead(book.id)
            if let override = viewerWindowOverride { override(prepared); return }
            let controller = EPUBReaderWindowController(prepared: prepared, suppressResumeDialog: resumeDirect)
            wireRemoteEPUBWindow(controller)
            ViewerWindowRegistry.shared.finishOpen(identity, controller: controller)
            controller.present()
        } catch is CancellationError {
            // G72 N9 (3): 取り消しは「開けない本」ではない。エラーを出さずにやめる。
            ViewerWindowRegistry.shared.cancelOpen(identity)
            Self.epubLog.debug("openRemoteEPUBReader: cancelled bookID=\(book.id, privacy: .public)")
        } catch RemoteEPUBPrepareError.noRenderer {
            errorText = String(localized: "電子書籍リーダーが使えません")
            ViewerWindowRegistry.shared.cancelOpen(identity)
        } catch RemoteEPUBPrepareError.downloadFailed {
            errorText = String(localized: "本を開けませんでした（電子書籍の取得に失敗）")
            ViewerWindowRegistry.shared.cancelOpen(identity)
        } catch {
            // G74 Task 2: 取り消しが別の型で届いても「開けない本」にしない。
            if Cancellation.isCancellation(error) || Task.isCancelled {
                ViewerWindowRegistry.shared.cancelOpen(identity)
                Self.epubLog.debug("openRemoteEPUBReader: cancelled bookID=\(book.id, privacy: .public)")
                return
            }
            Self.epubLog.warning("openRemoteEPUBReader: makeReaderView failed bookID=\(book.id, privacy: .public)")
            errorText = String(localized: "本を開けませんでした")
            ViewerWindowRegistry.shared.cancelOpen(identity)
        }
    }

    /// G54-S3c: リモートのテキスト EPUB を用意できなかった理由（利用者に見せる文言を分けるため）。
    private enum RemoteEPUBPrepareError: Error { case noRenderer, downloadFailed }

    /// G54-S3c: リモートのテキスト EPUB の reader を用意する（窓には載せない）。開く経路と巻送りの両方で使う。
    /// 巻送りでは、ダウンロードの間も呼び出し元の窓は今の本を表示している。
    /// G54-S3e: `holdPersistUntilMoved` は manifest が取れずに手元のファイルで開くとき true
    /// （サーバの読書位置を開いた直後の先頭で上書きしない・spec §2.1-8）。
    /// G74 Task 2: 試験から呼ぶため internal。
    func prepareRemoteEPUBReader(book: BookListItemDTO, initial: EPUBLocatorDTO?,
                                 version: String?, localFile: URL?, holdPersistUntilMoved: Bool = false)
        async throws -> EPUBReaderWindowController.PreparedBook {
        guard let renderer = EPUBAdapter.renderer else { throw RemoteEPUBPrepareError.noRenderer }
        let cache = remoteEPUBCache
        var fileURL = cache.fileURL(serverID: serverID, libraryUUID: libraryUUID, bookID: book.id, version: version)
        if let localFile, FileManager.default.fileExists(atPath: localFile.path) {
            fileURL = localFile
        } else if !FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let tmp = try await client.bookFile(libraryUUID: libraryUUID, bookID: book.id, libraryToken: libraryToken, onProgress: nil)
                fileURL = try cache.store(temporaryFile: tmp, serverID: serverID, libraryUUID: libraryUUID, bookID: book.id, version: version)
            } catch {
                // G74 Task 2: 取り消しは取り消しのまま上げる（受け手は `catch is CancellationError` で黙ってやめる）。
                // `bookFile` は取り消しを `RemoteClientError.cancelled` で投げうるので、型を `CancellationError` に揃える。
                if Cancellation.isCancellation(error) || Task.isCancelled { throw CancellationError() }
                Self.epubLog.warning("prepareRemoteEPUBReader: download failed bookID=\(book.id, privacy: .public)")
                throw RemoteEPUBPrepareError.downloadFailed
            }
        }
        let saved = initial.map { EPUBLocatorValue(spine: $0.spine, progress: $0.progress, cfi: $0.cfi, engine: $0.engine) }
        let reader: any EPUBReaderViewing
        do {
            reader = try await renderer.makeReaderView(url: fileURL, at: saved)
        } catch {
            // G74 Task 2: reader の用意の途中の取り消しも取り消しのまま上げる（renderer がどの型で投げても）。
            if Cancellation.isCancellation(error) || Task.isCancelled { throw CancellationError() }
            throw error
        }
        let row: BookRow
        do {
            row = Self.mapDetail(try await client.bookDetail(libraryUUID: libraryUUID, bookID: book.id, libraryToken: libraryToken))
        } catch {
            // G74 Task 2: 取り消しなら作った reader を片付けて取り消しを上げる（窓を開かない）。
            // 取り消しでない失敗は今までどおり一覧の値で続ける。
            if Cancellation.isCancellation(error) || Task.isCancelled {
                reader.tearDown()
                throw CancellationError()
            }
            row = Self.makeBookRow(from: book)
        }
        // 詳細が取り消しと同時に届いた場合も、窓を開かない。
        if Task.isCancelled {
            reader.tearDown()
            throw CancellationError()
        }
        // actor 境界を越える persist クロージャが MainActor 隔離の self を捕捉しないよう、
        // 必要な値（Sendable）をローカルにコピーしてから渡す（coverImage(_:) と同じ方針）。
        let client = self.client
        let libraryUUID = self.libraryUUID
        let libraryToken = self.libraryToken
        let bookID = book.id
        return EPUBReaderWindowController.PreparedBook(
            book: row, reader: reader, resumeLocator: saved,
            persist: { loc in
                let dto = EPUBLocatorDTO(spine: loc.spine, progress: loc.progress, cfi: loc.cfi, engine: loc.engine)
                Task {
                    do {
                        try await client.postEPUBProgress(libraryUUID: libraryUUID, bookID: bookID, locator: dto, libraryToken: libraryToken)
                    } catch {
                        Self.epubLog.debug("prepareRemoteEPUBReader: postEPUBProgress failed bookID=\(bookID, privacy: .public)")
                    }
                }
            },
            holdsPersistUntilMoved: holdPersistUntilMoved)
    }

    /// G54-S3c: リモートの EPUB の窓の巻送り・閉じる処理を配線する（文字倍率と配色は窓が当てる）。
    private func wireRemoteEPUBWindow(_ controller: EPUBReaderWindowController) {
        controller.resolveSibling = { [weak self] cur, dir in
            await self?.resolveRemoteEPUBSibling(after: cur.id, direction: dir) ?? .noSibling
        }
        // G54-S3c（spec §4.2）: 巻送りで開き直すときも、読みかけなら訊く。
        controller.openSibling = { [weak self] row in self?.reopenSiblingThroughTheOwner(row) }
        controller.onBookSwapped = { [weak self, weak controller] newBook in
            guard let self, let controller else { return }
            ViewerWindowRegistry.shared.reidentify(
                to: .remote(serverID: self.serverID.uuidString, libraryUUID: self.libraryUUID, bookID: newBook.id),
                controller: controller)
            // G35b と同じ: 巻送りで開いた瞬間に一覧を既読化する（サーバへの通知は位置の保存が担う）。
            self.markOpenedBookRead(newBook.id)
            LastReadTracker.shared.record(.remote(
                serverID: self.serverID, serverURL: self.client.baseURL.absoluteString,
                libraryUUID: self.libraryUUID, libraryName: self.libraryName,
                bookID: newBook.id, title: newBook.title, locked: self.locked))
        }
        controller.onClose = { [weak controller] in
            guard let controller else { return }
            ViewerWindowRegistry.shared.unregister(controller: controller)
        }
    }

    /// G54-S3c: リモートの EPUB の窓の次（前）の巻。テキスト EPUB なら reader まで用意して返す。
    /// 判定は DL 済みならそのファイル、無ければ manifest（`RemoteEPUBRouting`）。
    /// 未ダウンロードで manifest が取れなければ今の本のまま（`SiblingVolumeKind.remoteDecision`）。
    /// トークン失効（`.libraryLocked`）は書庫側の既存の処理（施錠・パスワードを求める）へ送り、今の本のまま。
    /// G54-S3e: 取り込み済みでテキスト以外なら manifest を取らない。開き直すときは取った manifest を引き継ぐ。
    func resolveRemoteEPUBSibling(after bookID: Int, direction: EPUBReaderWindowController.SiblingDirection,
                                  reader: (any EPUBReading)? = EPUBAdapter.reader)
        async -> EPUBReaderWindowController.SiblingResolution {
        let dto: BookListItemDTO?
        do {
            dto = try await client.adjacentVolume(
                libraryUUID: libraryUUID, bookID: bookID,
                direction: direction == .next ? "next" : "prev", libraryToken: libraryToken)
        } catch let e as RemoteClientError {
            // G54-S3e 最終レビュー: 本当の失敗（オフライン・タイムアウト・サーバ障害・404 等）を黙って
            // 「なし」にしない——窓は今の本のまま「開けません」。
            // G74: 取り消しは「なし」でも「開けません」でもなく `.cancelled`（窓は何も出さない）。
            // 本当に次の巻が無いことは、成功した応答の `book: null`（下の `guard let dto`）で分かる。
            // G54-S3e smoke fix: 404 は「該当なし」ではなくサーバ側が書庫を閉じた/本が無くなったことを
            // 意味する（`siblingFetchOutcome` 参照）。
            switch e.siblingFetchOutcome {
            case .locked:
                presentRemoteError(e)
                return .failed
            case .cancelled:
                return .cancelled
            case .unavailable:
                return Task.isCancelled ? .cancelled : .failed
            }
        } catch {
            // G74: `CancellationError` などの取り消しを「なし」にしない。それ以外は今までどおり。
            if Cancellation.isCancellation(error) || Task.isCancelled { return .cancelled }
            return .noSibling
        }
        guard let dto else { return .noSibling }
        let downloaded = offlineStore.all().first {
            $0.serverID == serverID && $0.libraryUUID == libraryUUID && $0.detail.id == dto.id
        }
        let localFile = downloaded.map { offlineStore.fileURL(for: $0) }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let localKind: SiblingVolumeKind?
        if let localFile {
            localKind = await SiblingVolumeKind.probeLocal(path: localFile.path, reader: reader).kind
            // G74 最終レビュー: 取り消された判定は `.textEPUB` に倒れるので、その判定では先へ進まない。
            if Task.isCancelled { return .cancelled }
        } else {
            localKind = nil
        }
        // G54-S3e（spec §2.1-7）: 取り込み済みでテキスト以外なら `.reopen` に決まる。開き直した先は手元のファイルで
        // 読むので manifest は要らない。
        guard SiblingVolumeKind.remoteNeedsManifest(localKind: localKind) else {
            return .reopen(Self.makeBookRow(from: dto))
        }
        // 位置の初期値と（未 DL なら）判定の両方に manifest を使う（初回オープンと同じ）。
        let m: ManifestDTO?
        switch await fetchSiblingManifest(dto.id) {
        case .locked: return .failed
        case .cancelled: return .cancelled
        case .unavailable: m = nil
        case .fetched(let got): m = got
        }
        switch SiblingVolumeKind.remoteDecision(localKind: localKind, manifestFetched: m != nil,
                                                filename: dto.filename, manifestFormat: m?.format) {
        case .failed:
            Self.epubLog.warning("resolveRemoteEPUBSibling: manifest unavailable bookID=\(dto.id, privacy: .public)")
            return .failed
        case .reopen:
            // G54-S3e（spec §2.1-6）: 開き直す側（openViewer）が取り直さないよう、判定に使った manifest を引き継ぐ。
            if let m { manifestHandoff.put(id: dto.id, value: m) }
            return .reopen(Self.makeBookRow(from: dto))
        case .swap:
            break
        }
        do {
            return .swapIn(try await prepareRemoteEPUBReader(book: dto, initial: m?.epubLocator, version: m?.etag,
                                                             localFile: localFile, holdPersistUntilMoved: m == nil))
        } catch is CancellationError {
            // G72 N9 (3): 取り消しは失敗の表示にしない。
            return .cancelled
        } catch {
            // G74: 取り消しがどの型で届いても「開けません」にしない。
            if Cancellation.isCancellation(error) || Task.isCancelled { return .cancelled }
            Self.epubLog.warning("resolveRemoteEPUBSibling: prepare failed bookID=\(dto.id, privacy: .public)")
            return .failed
        }
    }

    /// 読む方向をサーバへ同期する（R トークンでも /direction 経由で可）。
    func setRemoteDirection(bookID: Int, direction: PageDirection?) async {
        let s: String? = direction.map { $0 == .rightToLeft ? "rtl" : "ltr" }
        do {
            try await client.updatePageDirection(libraryUUID: libraryUUID, bookID: bookID, direction: s, libraryToken: libraryToken)
            // 詳細ペインへ即反映するため、選択中の本なら詳細を再取得する。
            // これが無いと PageDirectionPicker が古い値のままで「編集できない」ように見える。
            if selection == bookID {
                await selectBook(bookID)
            }
        } catch {
            errorText = String(localized: "読む方向の同期に失敗しました")
        }
    }

    /// G17 T6b: ManifestDTO.pageOverrides（page_index(String) → mode(Int)）を
    /// ResolvedViewerState.overrides（[Int: PageLayoutOverride]）に変換する。
    /// 不正なキー/値（数値化できない・0/1 以外）は黙って捨てる（防御的デコード）。
    private static func decodePageOverrides(_ dto: [String: Int]?) -> [Int: PageLayoutOverride] {
        guard let dto else { return [:] }
        var out: [Int: PageLayoutOverride] = [:]
        for (key, mode) in dto {
            guard let page = Int(key), let ov = PageLayoutOverride(rawValue: mode) else { continue }
            out[page] = ov
        }
        return out
    }

    /// BookListItemDTO から ViewerWindowController が必要とする最小限の BookRow を合成する。
    /// path は nil（リモートなので実ファイル参照は無い）だが、ViewerWindowController は
    /// content（RemoteBookContent）経由で読むため path には依存しない。
    private static func makeBookRow(from dto: BookListItemDTO) -> BookRow {
        BookRow(
            id: dto.id,
            title: dto.title,
            author: dto.author,
            genre: nil,
            path: nil,
            dateAdded: dto.dateAdded,
            playDate: dto.lastReadAt,
            bookType: dto.bookType,
            fileType: 0,
            pages: dto.pages,
            rating: dto.rating,
            unseen: dto.unseen,
            keywordA: nil,
            keywordB: nil,
            keywordC: nil,
            neta: nil,
            series: dto.series,
            volume: dto.volume
        )
    }

    /// G54-S3e: 次の巻の manifest を取った結果。錠の失効は `presentRemoteError` 済み（呼び出し側は留まるだけ）。
    enum SiblingManifest {
        case fetched(ManifestDTO)
        case unavailable
        case locked
        /// G74: 取得の途中で取り消された。呼び手は何もしない（`.unavailable`＝「開けません」にしない）。
        case cancelled
    }

    /// G54-S3e: 次の巻の manifest を取る（画像ビューアの巻送りと EPUB の窓の巻送りで同じ扱いにする）。
    func fetchSiblingManifest(_ bookID: Int) async -> SiblingManifest {
        do {
            let m: ManifestDTO
            if let override = siblingManifestFetchOverride {
                m = try await override(bookID)
            } else {
                m = try await client.manifest(libraryUUID: libraryUUID, bookID: bookID, libraryToken: libraryToken)
            }
            // G74 最終レビュー: 取り消された後に遅れて届いた manifest でも巻を替えない・預けない。
            // （ここは `value(within:)` の内側を通らないので、見ているのは利用者の取り消しだけ。）
            if Task.isCancelled { return .cancelled }
            return .fetched(m)
        } catch {
            // G74: 取り消しは `.unavailable`（＝「開けません」）にしない。
            if Cancellation.isCancellation(error) || Task.isCancelled { return .cancelled }
            if let e = error as? RemoteClientError, case .libraryLocked = e {
                presentRemoteError(e)
                return .locked
            }
            return .unavailable
        }
    }

    /// G54-S3e（spec §2.1-6）: 本を開くときの manifest。`handed` は `openViewer` の先頭で（どの早期 return
    /// よりも前に）取り出しておいた、同じ本の預かり（1 回限り）。非 nil ならそれを使い、無ければ取る。
    /// 2 回取ると 2 回目だけ失敗して、窓を閉じた後に開けなくなる。
    /// G54-S3e fix round 1: `take` はここではなく `openViewer` の先頭で行う——`beginOpen` の早期 return
    /// を含む「この関数が実際に manifest を使うかどうか」より前に消費しないと、早期 return した呼び出しの
    /// 預かりが残ったまま、後の無関係な open が `maxAge` 内に拾ってしまう。
    /// 混雑で断られたら 1 回だけ取り直す。手元のコピーで開ける本では使わない（取り直しの待ちの分だけ遅れる）。
    private func manifestForOpening(bookID: Int, handed: ManifestDTO?) async -> OpeningManifest {
        if let handed { return .fetched(handed) }
        do {
            return .fetched(try await retryingOnceWhenBusy {
                try await client.manifest(libraryUUID: libraryUUID, bookID: bookID, libraryToken: libraryToken)
            })
        } catch let e as RemoteClientError {
            switch e {
            case .libraryLocked, .limited(RequestLimitCode.busy.rawValue, _, _): return .refused(e)
            default: return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    /// `manifestForOpening` の結果。取り消しは分けない（呼び手が `Task.isCancelled` を先に見る）。
    private enum OpeningManifest {
        case fetched(ManifestDTO)
        /// 書庫の施錠か、取り直しても続いた混雑。呼び手は `presentRemoteError` に渡し、本を開かない。
        case refused(RemoteClientError)
        case unavailable
    }

    /// G54-S3cd 最終レビュー Minor: 画像ビューアの `onOpenInEPUBReader` と EPUB の窓の `openSibling` は
    /// どちらも「次の巻を所有者の通常の経路（openBookByID）で開き直す」だけの同じ中身なので、ここへ集約する。
    private func reopenSiblingThroughTheOwner(_ row: BookRow) {
        Task { await openBookByID(row.id, resumeDirect: false) }
    }

    /// 隣接巻をサーバから解決し NextVolume を組む。該当なしは nil。
    /// content は RemoteBookContent（ストリーミング）なので未 DL の巻でも再生できる。
    /// G54-S3c: 次の巻がテキスト EPUB なら `.openInEPUBReader`。
    /// G54-S3e: 錠の失効は書庫側へ送って留まる（`.unavailable`、文言は EPUB の窓と揃える）。manifest が
    /// 取れない未 DL の巻は「開けません」で留まる（以前は nil ＝「次の巻なし」）。テキスト EPUB へ渡すときは
    /// manifest を引き継ぐ。
    /// G54-S3e 最終レビュー: `adjacentVolume` が投げた本当の失敗（オフライン・タイムアウト・サーバ障害・404 等）も
    /// 「次の巻なし」ではなく「開けません」。
    /// G74: 取り消し（隣接巻・manifest のどちらの途中でも）は `.cancelled`（窓は何も出さない）。
    /// 本当に次の巻が無いのは、成功した応答の `book: null` だけ（nil）。
    /// G54-S3e smoke fix: 404（サーバが書庫を閉じた/本が無くなった）は「該当なし」ではない
    /// （`siblingFetchOutcome` 参照）。
    func resolveRemoteVolume(after bookID: Int, direction: String,
                             reader: (any EPUBReading)? = EPUBAdapter.reader) async -> VolumeLoad? {
        let forward = direction == "next"
        let dto: BookListItemDTO?
        do {
            dto = try await client.adjacentVolume(
                libraryUUID: libraryUUID, bookID: bookID,
                direction: direction, libraryToken: libraryToken)
        } catch let e as RemoteClientError {
            // G54-S3e（spec §2.1-5）: EPUB の窓（`resolveRemoteEPUBSibling`）と揃える。
            switch e.siblingFetchOutcome {
            case .locked:
                presentRemoteError(e)
                return .unavailable(note: VolumeHandover.unavailableNote(forward: forward))
            case .cancelled:
                return .cancelled
            case .unavailable:
                if Task.isCancelled { return .cancelled }
                return .unavailable(note: VolumeHandover.unavailableNote(forward: forward))
            }
        } catch {
            // G74: `CancellationError` などの取り消しを「次の巻なし」にしない。それ以外は今までどおり。
            if Cancellation.isCancellation(error) || Task.isCancelled { return .cancelled }
            return nil
        }
        guard let dto else { return nil }
        // G17 T6b: DL 判定を先出しし override 取得可否を決める（オフライン読み出し時はネットワーク
        // 回避のため manifest を取得しない — 初回オープン時の分岐と同じ方針）。
        let offlineEntry = offlineStore.all().first {
            $0.serverID == serverID && $0.libraryUUID == libraryUUID && $0.detail.id == dto.id
        }
        var remoteOverrides: [Int: PageLayoutOverride] = [:]
        // G26 Codex Important #3: 巻送りも初回オープンと同じく manifest 1 回分のスナップショット
        // （pageCount / damageNote / override / etag）を束で持ち回る。damageNote だけ別リクエストに
        // すると、巻送り先が破損本のときに「破損していない」と誤認して位置を書き戻しうる。
        var snapshot: RemoteBookSnapshot?
        var manifest: ManifestDTO?
        if offlineEntry == nil {
            switch await fetchSiblingManifest(dto.id) {
            case .locked: return .unavailable(note: VolumeHandover.unavailableNote(forward: forward))
            case .cancelled: return .cancelled
            case .unavailable: break
            case .fetched(let m):
                remoteOverrides = Self.decodePageOverrides(m.pageOverrides)
                snapshot = RemoteBookSnapshot(manifest: m)
                manifest = m
            }
        }
        // G54-S3c: DL 済みのテキスト EPUB は BookContentFactory が同期で成功してしまう（0 ページで止まる）ので先に見分ける。
        // G54-S3e（spec §2.2）: 画像本 EPUB は判定で開いた handle を使う（同じ本を 2 回開かない）。
        var dlImageBook: (any EPUBImageBookReading)?
        if let dl = offlineEntry {
            let url = offlineStore.fileURL(for: dl)
            let probe = await SiblingVolumeKind.probeLocal(path: url.path, reader: reader)
            // G74 最終レビュー: 取り消された判定は `.textEPUB` に倒れる（画像の窓が閉じて EPUB の窓が開く）ので、先に見る。
            if Task.isCancelled { return .cancelled }
            if probe.kind == .textEPUB {
                return .openInEPUBReader(Self.makeBookRow(from: dto))
            }
            dlImageBook = probe.imageBook
        }
        // 4.2c-3 (自由記載#1/#3): 次巻が DL 済みならオフラインから読む（負荷削減）＋ソースラベルを
        // 巻ごとに付け替える。未 DL はリモート解決のまま「リモート」バッジに更新する。
        if let dl = offlineEntry,
           let made = try? SiblingVolumeKind.content(
               reusing: dlImageBook,
               orMake: { try BookContentFactory.make(for: offlineBookRow(dl, fileURL: offlineStore.fileURL(for: dl))) }) {
            let row = offlineBookRow(dl, fileURL: offlineStore.fileURL(for: dl))
            let state = ResolvedViewerState(
                spreadEnabled: ViewerSettings.shared.spreadByDefault,
                coverOffset: true,
                lastPage: max(0, dto.lastPage ?? 0),
                overrides: remoteOverrides
            )
            return .swap(NextVolume(content: made, book: row, state: state, sourceLabel: String(localized: "オフライン")))
        }
        // レビュー Minor3 fix: ここに到達するのは (a) offlineEntry == nil（上の manifest 取得済み）、
        // または (b) offlineEntry != nil だが BookContentFactory.make が失敗した場合。(b) は
        // offlineEntry == nil ガードにより上の manifest 取得をスキップされているため、スナップショットが
        // 未取得のままになる。この稀な失敗経路でだけ、まだ取得していなければここで一度だけ取得する
        // （offlineEntry == nil の通常経路は既にフェッチ済みなので二重フェッチしない＝共通経路に
        // 追加のネットワーク往復は発生しない）。
        if offlineEntry != nil, snapshot == nil {
            switch await fetchSiblingManifest(dto.id) {
            case .locked: return .unavailable(note: VolumeHandover.unavailableNote(forward: forward))
            case .cancelled: return .cancelled
            case .unavailable: break
            case .fetched(let m):
                remoteOverrides = Self.decodePageOverrides(m.pageOverrides)
                snapshot = RemoteBookSnapshot(manifest: m)
                manifest = m
            }
        }
        // G26 Codex Important #3: manifest が取れなければ次巻は開かない。ページ数も破損判定も分からないまま
        // 開くと、打ち切りゲートが無効な状態で読書位置を書き戻すことになる。
        // G54-S3e（spec §2.1-5）: 窓は閉じずに「開けません」（以前は nil ＝「次の巻なし」と誤って出ていた）。
        guard let snapshot, let manifest else {
            return .unavailable(note: VolumeHandover.unavailableNote(forward: forward))
        }
        // G54-S3c: テキスト EPUB はページ経路が無い（manifest の pageCount は 0）。EPUB の窓へ渡す。
        if SiblingVolumeKind.remote(filename: dto.filename, manifestFormat: manifest.format) == .textEPUB {
            // G54-S3e（spec §2.1-6）: 開く側（openViewer）が取り直さないよう、判定に使った manifest を引き継ぐ。
            manifestHandoff.put(id: dto.id, value: manifest)
            return .openInEPUBReader(Self.makeBookRow(from: dto))
        }
        let state = ResolvedViewerState(
            spreadEnabled: ViewerSettings.shared.spreadByDefault,
            coverOffset: true,
            lastPage: max(0, dto.lastPage ?? 0),
            overrides: remoteOverrides
        )
        let content = RemoteBookContent(
            client: client, serverID: serverID, libraryUUID: libraryUUID,
            bookID: dto.id, libraryToken: libraryToken, maxWidth: RemoteViewerPage.maxWidth, snapshot: snapshot)
        let row = Self.makeBookRow(from: dto)
        return .swap(NextVolume(content: content, book: row, state: state, sourceLabel: String(localized: "リモート")))
    }

    // MARK: - G8a: リモート即時同期（SSE 購読・反映・再接続）

    /// G8a: settingsChanged 受信ごとに増分。ラベル override は View 所有（settings.remote*Override）のため
    /// state から直接触れない。View が `.onChange(of: settingsChangeToken)` で fetchLabels を再実行する。
    var settingsChangeToken = 0

    /// G8a Design 1: /events を購読し反映する。切断/一時障害は指数バックオフ再接続＋再接続時に
    /// reload(clearFirst:false) で取りこぼし回収。認証失効（401/403）は errorText に提示し再接続せず停止。
    /// View の `.task {}` から `await` で呼ぶ（view 消滅で .task がキャンセル→ループ終了）。
    func runLiveSync() async {
        var backoff: Duration = .seconds(1)              // 1s→2s→4s…→最大30s（エラー時のみ増加）
        let maxBackoff: Duration = .seconds(5)   // G14: 30s→5s。接続エラー赤字の自動復帰を最大~5秒に短縮。
        while !Task.isCancelled {
            do {
                // throwing 購読。events() は非200/URLError を型付き RemoteClientError で終端 throw、
                // サーバ正常クローズは throw なし finish、キャンセルは静音 finish。
                for try await event in client.events(libraryToken: libraryToken) {
                    handleLiveEvent(event)
                }
                if Task.isCancelled { break }
                backoff = .seconds(1)                    // 正常クローズ＝接続は成立していた→リセット
                await liveReload()                       // 取りこぼし回収（位置保持）
                try? await Task.sleep(for: backoff)
            } catch let e as RemoteClientError {
                if Task.isCancelled { break }
                switch e {
                case .libraryLocked:
                    // G25d: ライブラリトークンが失効した。捨てて解錠フォームを出し直す。
                    invalidateLibraryToken()
                    return                               // 再接続しない（解錠後に張り直す）
                case .unauthorized, .forbidden, .forbiddenWithReason:
                    errorText = Self.message(for: e)     // 認証失効を提示（unlock 導線は locked/unlock UI が担う）
                    return                               // 再接続しない
                default:
                    await liveReload()                   // .offline/.timeout/.server 等は一時障害（位置保持）
                    try? await Task.sleep(for: backoff)
                    backoff = min(backoff * 2, maxBackoff)
                }
            } catch {
                if Task.isCancelled { break }
                await liveReload()                       // 位置保持
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, maxBackoff)
            }
        }
    }

    /// G8a whole-branch-review Important #2: SSE イベントは実反映せず pending フラグに畳み込む。ホストの
    /// 一括編集（applyPatch(bookIDs:)）は N 件の .bookChanged を連続送出するため、~200ms のデバウンス窓で
    /// 1 回の reload/選択再取得/スタンプ再読込に集約し、大量一括編集時の reload storm（体感カクつき）を防ぐ。
    /// 試験から呼ぶため internal（本体では `runLiveSync` だけが呼ぶ）。
    func handleLiveEvent(_ event: LiveEvent) {
        // G13: .connected はクライアント合成イベントで対象ライブラリを持たない（library == ""）ため、
        // 他イベントと違い library スコープ guard の対象外にする（誤って早期 return されると reload が発火しない）。
        if case .connected = event {
        } else {
            guard event.library == libraryUUID else { return }   // scope で絞られるが念のため
        }
        switch event {
        case .connected:
            // G13: SSE 接続（再接続含む）確立時に一覧を再取得。reload 冒頭で errorText=nil、
            // 成功で赤字が消える（サーバ再起動→復帰後の残留を解消）。取りこぼしも回収。
            // Minor #3: 切断中に他クライアントで本/お気に入りが増減している可能性があるため、
            // 再接続時にサイドバー件数とお気に入り判定も更新する（favoriteBookIDs は canEdit gate 済み）。
            Task { await liveReload() }                  // 位置保持（reconnect で先頭に戻さない）
            Task { await refreshCounts() }
            Task { await refreshFavoriteIDs() }
            // 切断中に別のクライアントが施錠を変えたかもしれないので読み直す。
            Task { await refreshLockStateFromServer() }
        case .bookChanged(_, let bookID):
            // setRating/setUnseen と同一の反映イディオム（単一本 GET は無い・progress 非 publish で低頻度）。
            pendingLiveReload = true
            if selection == bookID { pendingLiveSelectionRefresh = bookID }
        case .structureChanged:
            pendingLiveReload = true
            Task { await refreshCounts() }   // G14: 本の追加/削除で総数が変わるためサイドバー件数も更新
            // Minor #2: 本の追加/削除・お気に入りシェルフ所属変更で favoriteBookIDs が stale になり、
            // お気に入りトグルのラベル（追加/削除）がずれるため再取得する（canEdit gate 済み）。
            Task { await refreshFavoriteIDs() }
        case .settingsChanged:
            pendingLiveStampReload = true
            // 施錠の設定・解除も設定の変化として届く。保守の表示が使う `lockIsSet` を読み直す。
            Task { await refreshLockStateFromServer() }
        case .maintenanceProgress(_, let job, let done, let total):
            // maintenanceActive ゲート: サーバは progress を fire-and-forget Task で emit するため、
            // まれに finished の後に届く（順序保証なし）。ゲートが false（未実行 or 完了済み）の間は無視し、
            // 完了で clear 済みの maintenanceJob が遅延イベントで再び埋まる事故（進捗バーが止まって見える）を防ぐ。
            if maintenanceActive {
                if lockIsSet {
                    // 施錠した書庫のイベントは数が 0。進み具合は maintenance/status から取る。
                    Task { await refreshMaintenanceProgressFromStatus() }
                } else {
                    maintenanceJob = MaintenanceUIState(job: job, done: done, total: total)
                }
            }
        case .maintenanceFinished(_, _, let outcome, let count):
            maintenanceActive = false
            maintenanceJob = nil
            switch (outcome, lockIsSet) {
            // 施錠した書庫のイベントは数が 0 なので、件数を出さない文にする。
            case ("cancelled", true):  maintenanceResult = String(localized: "中断しました")
            case ("cancelled", false): maintenanceResult = String(localized: "中断しました（\(count) 件処理済み）")
            case ("failed", _):        maintenanceResult = String(localized: "メンテナンスに失敗しました")
            case (_, true):            maintenanceResult = String(localized: "メンテナンスが終わりました")
            default:                   maintenanceResult = String(localized: "\(count) 件を更新しました")
            }
            // 完了時の structureChanged は別途届き reload を誘発する（表紙更新）。progress/finished 自体は
            // reload を誘発しない（進捗 UI のみ）。
        }
        // 予約を立てないイベント（保守の進み具合・接続）で、走っている反映を取り消さない。
        if hasPendingLiveEvents { scheduleLiveFlush() }
    }

    private var pendingLiveReload = false
    private var pendingLiveStampReload = false
    private var pendingLiveSelectionRefresh: Int?
    private var hasPendingLiveEvents: Bool {
        pendingLiveReload || pendingLiveStampReload || pendingLiveSelectionRefresh != nil
    }
    private var liveFlushTask: Task<Void, Never>?
    /// G12b-3b Task 1: 一括編集（applyRemotePatchMulti）実行中は SSE 自エコーによる reload を抑止する。
    /// pending フラグ自体は落とさず、batch 終了後の 1 回の flush でまとめて反映する（他タスク未使用）。
    /// レビュー指摘対応: startBatchEdit が旧 batch を await せず新 Task を起動しうるため（重複実行）、
    /// bool ではなく参照カウントで管理し、最後の batch が終わるまで抑止を継続する（reentrant）。
    @ObservationIgnored private var activeBatchCount = 0

    /// バーストを ~200ms 窓で 1 回に集約。イベントごとに再スケジュールし、静止後に flush する。
    private func scheduleLiveFlush() {
        liveFlushTask?.cancel()
        liveFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await self?.flushLiveEvents()
        }
    }

    private func flushLiveEvents() async {
        // G12b-3b Task 1: batch 実行中は自エコー reload を抑止（batch 末尾で自前 reload するため冗長かつ有害）。
        // pending は落とさず、batch 終了後の flush で 1 回だけ反映する。
        if activeBatchCount > 0 { return }
        // この窓で施錠を設定している間も、鍵を受け取るまで待つ（鍵なしで取ると断られ、スタンプやラベルが消える）。
        if isSettingLock { return }
        let doReload = pendingLiveReload
        let doStamps = pendingLiveStampReload
        let sel = pendingLiveSelectionRefresh
        pendingLiveReload = false
        pendingLiveStampReload = false
        pendingLiveSelectionRefresh = nil
        if doReload {
            await liveReload()   // .structureChanged/.bookChanged 反映も位置保持
            if Task.isCancelled {
                restorePendingLiveEvents(reload: true, selection: sel, stamps: doStamps)
                return
            }
            facetLiveVersion &+= 1   // 取り消された反映では進めない（やり直しの分と二重に列を取り直さない）
        }
        if let sel, selection == sel {
            await selectBook(sel)
            if Task.isCancelled {
                restorePendingLiveEvents(reload: false, selection: sel, stamps: doStamps)
                return
            }
        }
        if doStamps {
            await loadStampDefinitions()                 // スタンプ定義（observable）を即時反映
            if Task.isCancelled {
                restorePendingLiveEvents(reload: false, selection: nil, stamps: true)
                return
            }
            settingsChangeToken &+= 1                    // View にラベル override 再取得を促す
        }
    }

    /// 途中で取り消された反映の、終わっていない分を予約に戻す（次の反映が引き継ぐ）。
    /// 待つ間に選んだ本の新しい予約が入っていたら、それを残す。
    private func restorePendingLiveEvents(reload: Bool, selection: Int?, stamps: Bool) {
        if reload { pendingLiveReload = true }
        if stamps { pendingLiveStampReload = true }
        if pendingLiveSelectionRefresh == nil { pendingLiveSelectionRefresh = selection }
    }

    // MARK: - Error messages

    /// サーバが上限で断ったときの、サーバの文。ほかの失敗は nil（呼び手が自分の文を出す）。
    static func limitMessage(for error: any Error) -> String? {
        if case RemoteClientError.limited(_, let message, _) = error { return message }
        return nil
    }

    /// サーバが理由を付けて断ったとき（上限・code の付いた 403）の、サーバの文。ほかの失敗は nil。
    private static func refusalMessage(for error: any Error) -> String? {
        guard let error = error as? RemoteClientError else { return nil }
        switch error {
        case .limited, .forbiddenWithReason: return message(for: error)
        default: return nil
        }
    }

    static func message(for error: RemoteClientError) -> String {
        switch error {
        case .offline: return String(localized: "サーバに接続できません（ネットワーク/アドレスを確認）")
        case .timeout: return String(localized: "接続がタイムアウトしました")
        case .unauthorized: return String(localized: "トークンが無効です")
        case .forbidden: return String(localized: "アクセスが拒否されました")
        case .wrongPassword: return String(localized: "パスワードが違います")
        case .forbiddenWithReason(_, let message): return message   // サーバが Accept-Language で訳した文
        case .libraryLocked: return String(localized: "ライブラリのパスワードが変更されました。解錠し直してください。")
        case .notFound: return String(localized: "見つかりませんでした")
        case .badRequest(let msg): return msg ?? String(localized: "リクエストが不正です")
        case .server(let code): return String(localized: "サーバエラー（\(code)）")
        case .decoding: return String(localized: "応答の解析に失敗しました")
        case .badResponse: return String(localized: "不正な応答を受信しました")
        // G21 #4: 実際にはキャンセル追い越しを握り潰す呼び出し元（liveReload）では表示されないが、
        // message(for:) は switch の網羅性のため文言を用意しておく。
        case .cancelled: return String(localized: "操作が中断されました")
        // #12: サーバ応答が上限を超え中断（クライアント側 DoS 対策）。
        case .responseTooLarge: return String(localized: "サーバの応答が大きすぎるため中断しました")
        // G76: サーバが訳した文をそのまま（通常は searchError に出し、ここは通らない）。
        case .searchQuery(_, let message): return message
        case .limited(_, let message, _): return message   // サーバが Accept-Language で訳した文
        }
    }
}
