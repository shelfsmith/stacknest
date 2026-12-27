// SPDX-License-Identifier: MIT
import AppKit
import SwiftUI
import LibraryStore
import StackroomFormat
import ImageCache
import AppCore
import ArchiveAdapter
import LibraryServer
import EPUBAdapter
import RemoteClient
import OSLog

@Observable
@MainActor
final class AppState {
    let bundleURL: URL
    let bundle: LibraryBundle

    var database: Database?
    var displayedBooks: [BookRow] = []
    var thumbnailLoader: ThumbnailLoader?
    /// G4c: 本ごとの表紙版数。外部要因（リモート編集）で表紙が変わった本だけ bump し、その本の
    /// ローカル表紙ビュー（BookCell/DetailPaneView）を再取得させる。グローバル bump は高頻度イベント
    /// （progress/rating 等）で可視グリッド全体をフリッカさせるため per-book にする。
    var coverVersionByBook: [Int: Int] = [:]
    var error: AppError?
    /// G60: テストが別の suite の設定を差し込めるよう `var` にした（本番は常に `.shared`）。
    @ObservationIgnored var viewerSettings: ViewerSettings = .shared
    /// G60: 参照ファイルで外部ビューアへ渡す道具（テストは差し替える）。
    @ObservationIgnored var viewerHandoff: ExternalViewerHandoff = .live
    /// 複数の本を外部ビューアへ渡すとき、用意を始めてからこの時間が経ったら、それまでに用意できた本を先に渡す
    /// （`openInExternalViewerSyncing`。試験で縮める）。
    @ObservationIgnored var handoffBatchBudget: Duration = .seconds(2)
    /// G64: 足した拡張子の一覧（テストは固定の一覧を渡す。App のテストは本物の UserDefaults の上で動くので、
    /// `UserExtensionStore.shared` を書き換えない）。
    @ObservationIgnored var userExtensions: () -> UserExtensionMap = { UserExtensionStore.shared.snapshot }
    /// G64: 足した拡張子の本を参照ファイルで渡す前に、StackNest がページとして読めるかを確かめる（テストは数える）。
    @ObservationIgnored var canServePages: @Sendable (String, UserExtensionMap) async -> Bool = { path, list in
        await BookReadability.canServePages(path: path, userExtensions: list)
    }
    /// G62（spec §6.7）: ブラウザ区画の問い合わせの本体。`Task.detached` の中（MainActor の外）で呼ばれる。
    /// テストは差し替えて、どのスレッドで走ったかを記録する。
    @ObservationIgnored var facetQuery: @Sendable (Database, LocalFacetQueryInput) throws -> [String] = { db, input in
        try db.distinctValues(forColumn: input.columnSQL, query: input.query, sidebarScope: input.scope,
                              filter: input.filter, browserConstraints: input.upperConstraints,
                              allowsPathSearch: true)
    }
    /// G10: 詳細ペインの表紙表示トグル（per-browser・このウィンドウ専用・既定 true）。
    /// ツールバーボタンで切り替え、DetailPaneView(showCover:) に注入する。
    var showDetailCover: Bool = true

    /// G25b-1r: **このセッションでパスワード検証に成功したか**（このウィンドウ限定・永続しない）。
    /// #7 以前は `LibraryWindowContainer` の `@State` にしか無く、`ResumeLastReadCoordinator` から
    /// 「解錠済みか」を判定できなかった。単一の真実をここに置き、View はこれを読む。
    ///
    /// **「施錠されていない」はこのフラグで表さない。** 未施錠庫も false のままにする。
    /// 未施錠を true で表すと、開いた後に施錠された場合（設定シート／CLI・MCP／共有サーバ経由の
    /// `reloadLockSettings()`）に「解錠していないのに解錠済み」となり ⌘⇧O がロックを迂回する。
    /// 施錠の有無は `ResumeGate` が `librarySettings` から都度読むため、施錠経路を増やしても
    /// ここに手当てを足す必要はない（リモート経路の `libraryToken != nil` と同じ意味論）。
    ///
    /// `closeBundle()` と `handleWindowWillClose` でリセットされるため、
    /// **窓を閉じれば再解錠が必要**（#7 の意図を維持）。
    ///
    /// G25c: **どのハッシュを検証したかを保持する**（真偽値では「検証したハッシュとは別のパスワードに
    /// 差し替えられた」場合を区別できない）。設定するときは `markUnlocked(hash:)` を使う。
    private var verifiedHash: String?

    /// G25c: このセッションで**現在有効なパスワード**の検証に成功したか。
    /// `verifiedHash` と現在のハッシュを突き合わせるため、**ハッシュが差し替えられた時点で自動的に失効する**
    ///（例: 解錠 → 設定シートで施錠解除 → 外部から別パスワードで施錠。真偽値だと解錠済みのまま素通りしていた）。
    var isUnlocked: Bool {
        guard let verifiedHash, let current = librarySettings?.lockPasswordHash else { return false }
        return verifiedHash == current
    }

    /// G25c: 解錠成功（または本人によるパスワード設定）を記録する。
    /// 呼出点は 2 つだけに保つこと＝①解錠シートの成功 ②設定シートで本人がパスワードを設定したとき。
    func markUnlocked(hash: String?) {
        verifiedHash = hash
        // G39: 施錠庫は開いた時点では同期していない（メタデータを Finder へ書き出すため）。
        // 解錠できたここで初めて走らせる。同期対象が未設定なら中で即 return する。
        //
        // ★ `hash == nil` は「解錠」ではなく**リセット**。呼び出しの 5 箇所のうち 3 箇所が
        // これで、**施錠庫を開いた直後**（`StackNestApp.swift:701`）と**窓を閉じるとき**
        // （同 `:1267`）と `closeBundle()` が該当する。無条件に走らせると、
        // **解錠シートが出ている裏でメタデータが Finder へ書き出され**、
        // 窓を閉じる瞬間にも同期が始まる。**本人が解錠できたときだけ**にする。
        guard hash != nil else { return }
        loadFinderTagSyncSettingAndSyncOnce()
    }

    /// G25c: この庫が今このウィンドウで解錠を要するか。
    /// **解錠シートのゲートと ⌘⇧O のローカル判定が共有する唯一の述語**（別々に書くと乖離し、
    /// 乖離の方向によっては「シートが出ないまま resume が本を開く」＝施錠のバイパスになる）。
    /// 施錠の有無は `librarySettings` から都度読むため、開いた後に施錠されても追従する
    ///（`LibrarySettings` は `@Observable` なので View 側の再評価も自動で起きる）。
    var needsUnlock: Bool {
        ResumeGate.decide(isLocked: librarySettings?.lockPasswordHash != nil,
                          isUnlocked: isUnlocked) == .deferUntilUnlock
    }

    /// G25b-1r: 解錠後に開く予定の本（⌘⇧O が施錠庫に対して積む・解錠成功時に 1 回だけ消費）。
    /// リモート経路の `RemoteLibraryState.pendingOpenBookID` に対応する。
    var pendingResumeBookID: Int?

    /// 監視フォルダの自動取り込みの結果（G41）。
    var watchNotice = NoticeSlot()
    /// Finder タグ同期の結果（G39・枠は G41 で共通化）。
    var finderTagNotice = NoticeSlot()
    // G37 ③: テストが `closeBundle()` の停止順序を検証できるよう internal にしてある
    // （`database` / `librarySettings` と同様、テストからの直接注入・読み取りを許す）。
    var folderWatcher: FolderWatcher?

    // MARK: - Phase G39: Finder タグ同期（配線は AppState+FinderTags.swift）

    /// 同期対象のメタデータ項目（`nil` = 同期しない＝既定）。
    /// **DB を毎回読まずに済むようここに持つ** —— メニュー項目の有効/無効は頻繁に再評価される。
    /// 書き込みは `setFinderTagSyncField(_:)` 経由に限る（前回同期値の全消しがそこにあるため）。
    var finderTagSyncField: String?
    /// 走行中フラグ。**手動再照合の二重起動を止める唯一の場所。**
    var isFinderTagSyncRunning = false
    var finderTagSyncTask: Task<Void, Never>?
    /// G39: 実際に同期を走らせている `Task.detached` の本体。
    /// **親の `cancel()` は detached の子へ伝播しない**ので、中断するにはこれを持っておく必要がある。
    var finderTagSyncChild: Task<FinderTagSyncOutcome, Never>?
    /// 走らせるたびに増える通し番号。**中断した回の後始末が、次の回を壊さないようにするため**。
    /// `stopFinderTagSync()` は子を cancel するが**待ち受けタスクの完了は待たない**ので、
    /// 次の同期が始まった後に古い回の後始末が走りうる。番号が合わない後始末は何もしない。
    var finderTagSyncRunID = 0

    // v0.4a additions
    var selectedSidebarItem: SidebarItem? = .library
    var shelves: [PlaylistRow] = []  // kind != favorites のみ
    var favoritesShelfID: Int64?
    var favoritesBookIDs: Set<Int> = []
    var selectedBook: BookRow?

    // v0.4b additions
    var viewMode: ViewMode = .grid {
        didSet {
            guard oldValue != viewMode, let settings = librarySettings else { return }
            settings.viewMode = viewMode
        }
    }
    /// G76（spec §4.7）: 正規表現の書き方（`/…/`・`列名:/…/`）のときだけ打ち終わりを 0.3 秒待ってから一覧を引く。
    /// 普通の検索はすぐ引く。待ちの間は一覧も Browser pane も `acceptedSearchQuery` のまま。
    var searchQuery: String = "" {
        didSet {
            selectedBookIDs = []
            searchDebounceTask?.cancel()
            searchDebounceTask = nil
            if searchQuery != oldValue { failedSearch = nil }
            let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if RegexSearchQuery.looksLikeRegex(trimmed) {
                scheduleRegexSearch()
            } else {
                do { try refreshDisplayedBooks() } catch { self.error = .unexpected(error) }
            }
        }
    }
    /// G76: 正規表現の検索の打ち終わり待ちの長さ。
    static let regexSearchDebounce: Duration = .milliseconds(300)
    /// G76: 検索の書き間違い・時間切れの文（表示用。nil なら出さない）。アラートにはしない。
    private(set) var searchError: String?
    /// G76: 打ち終わり待ちを経て一覧が受け付けた最後の検索語（初めは ""）。エラーの間の一覧と Browser pane はこれで引く。
    private(set) var acceptedSearchQuery: String = ""
    /// G76: 失敗した検索語とその文。`searchQuery` が変わるまでこの語を試し直さない（時間切れで毎回 2 秒固まらない）。
    @ObservationIgnored private var failedSearch: (query: String, message: String)?
    /// G76: 打ち終わり待ちの Task（待ちが無ければ nil）。
    @ObservationIgnored private(set) var searchDebounceTask: Task<Void, Never>?
    /// G76: 打ち終わり待ちの眠り（試験は差し替えて、呼ばれた長さを記録し、明けるときを決める）。
    @ObservationIgnored var searchDebounceSleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    var selectedBookIDs: Set<Int> = [] {
        didSet { refreshDisplayedSelectedBooks() }
    }
    var librarySettings: LibrarySettings?

    /// このアプリ単位の UndoManager。SwiftUI `@Environment(\.undoManager)` が
    /// WindowGroup app では Edit menu の ⌘Z (responder chain 由来 undoManager) と
    /// 一致しないことが diagnostic ログで確認済 (2026-05-23): SwiftUI 環境変数で渡された
    /// undoManager に register しても Edit menu からの ⌘Z はそれを trigger しない。
    /// 構造的解決として AppState 自身が UndoManager を所有し、すべての register/undo を
    /// この instance に集約。Edit menu は SwiftUI `.commands` で AppState.undoManager に
    /// bind する (StackNestApp 側で実装)。
    let undoManager: UndoManager = {
        let um = UndoManager()
        um.levelsOfUndo = 0  // unlimited
        return um
    }()

    /// `undoManager.canUndo` / `canRedo` は AppKit の旧 KVO API で SwiftUI の
    /// `@Observable` dependency tracking では監視できない。register / undo / redo の
    /// たびにこの counter を bump することで SwiftUI に「stack state が変わった」と
    /// 通知し、Edit menu の disabled / actionName が再評価される。
    /// menu 側は `.disabled` closure 内で `undoStateVersion` を read することで
    /// dependency tracking を成立させる。
    var undoStateVersion: Int = 0

    // v0.5a additions
    /// Books whose IDs match selectedBookIDs, fetched fresh from displayedBooks.
    /// Used by detail pane for multi-select editing. Updated whenever
    /// selectedBookIDs or displayedBooks changes.
    var displayedSelectedBooks: [BookRow] = []

    /// Cached sorted view of displayedBooks. Updated when displayedBooks or
    /// listViewSort changes. Avoids re-sorting on every SwiftUI Table render
    /// (which traverses all 10K+ rows on each redraw).
    var sortedDisplayedBooks: [BookRow] = []

    /// 構造の版（G62・spec §6.4）。`sortedDisplayedBooks` を作り直したとき（`refreshSortedDisplayedBooks()`）
    /// だけ上がる。リスト（`BookTableCoordinator.syncFromAppState()`）はこれが変わると表全体を作り直す。
    /// 1 冊の中身の変更（外部の変更・巻送り）では上げない —— それは行の信号（`bookListChanges`）で知らせ、
    /// 表は変わった行だけを描き直す（外部の変更で並びが動いたときも、上げずに動いた行だけを外して入れ直す）。
    var sortedDisplayedBooksVersion: Int = 0

    /// Monotonically increasing counter bumped whenever the underlying DB books
    /// data changes (i.e., on every refreshDisplayedBooks call). BrowserColumnView
    /// uses this in its refreshTrigger so that adding/deleting books causes the
    /// Browser pane distinct-value lists to re-fetch immediately.
    var booksDataVersion: Int = 0

    /// G62（spec §6.4）: 行の信号。中身が変わった本を版つきで記録し、リストは前に見た版より後に変わった本の行だけを
    /// 描き直す。配列そのものを作り直したとき（`refreshSortedDisplayedBooks()`）は構造の版を上げ、こちらは空にする。
    var bookListChanges = BookListChanges()

    /// G62（spec §6.4）: 一覧に本があるか。親の View（`LibraryBrowserView`）は配列ではなくこれを読む
    /// （配列の 1 要素の差し替えで親の body 全体を評価し直さないため）。値が変わったときだけ代入する
    /// （古いツールチェーンの `@Observable` は同じ値の代入でも知らせた。Swift 6.3.3 では知らせないことを
    /// 確かめたが、それに頼らない）。
    private(set) var hasDisplayedBooks = false

    /// G62（spec §6.1）: `closeBundle()` の入口で true。配信の一覧から DB を閉じる前に外すために使う
    /// （`finishOpening` で false に戻す）。UI が観測する値ではない。
    @ObservationIgnored private(set) var isClosing = false

    // MARK: - Phase 2.8 B22: DB preventive safety

    /// B22: 開いた時点の file change counter。閉じる時にこれと比較して編集有無を判定する。
    private var lastChangeCounter: UInt32?
    /// B22: 同一セッションで二重にバックアップしないためのガード。
    private var didBackupThisSession = false

    /// B22: 終了時バックアップ・4.1b 配信対象列挙のため、開いている AppState を
    /// 弱参照で追跡する @Observable レジストリ。メンバー増減で SwiftUI 再描画が走る
    /// （NSHashTable 直持ちでは @Observable 非対応のため再描画されなかった: 4.1b smoke F2）。
    @MainActor static let activeInstances = AppStateRegistry()

    // MARK: - Phase 2.6a FX2: live sidebar badges

    /// シェルフの内容（条件・所属本）が変わるたびに bump する counter。
    /// SidebarView.shelfRow がこれを read することで、PlaylistRow の field が変化しない
    /// 内容変更（スマートシェルフ条件編集・本の追加/除外）でも badge を再評価させる。
    var shelvesContentVersion: Int = 0

    /// "ライブラリ" バッジ件数（@Observable で live 更新）。reloadSidebarCounts で更新。
    var libraryBookCount: Int = 0

    /// "最近の項目" バッジ件数（@Observable で live 更新）。reloadSidebarCounts で更新。
    var recentBookCount: Int = 0

    private static let logger = Logger(subsystem: "app.shelfsmith.stacknest", category: "AppState")
    private static let sortLogger = Logger(subsystem: "app.shelfsmith.stacknest", category: "Sort")
    private static let coverLogger = Logger(subsystem: "app.shelfsmith.stacknest", category: "CoverReflow")

    init(bundleURL: URL) {
        self.bundleURL = bundleURL
        self.bundle = LibraryBundle(url: bundleURL)
    }

    // MARK: - Phase 2.8 B22: backup helpers / corruption alerts

    enum CorruptionChoice { case restore, openAnyway, cancel }

    static func backupTimestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    static func presentCorruptionAlert() -> CorruptionChoice {
        let a = NSAlert()
        a.messageText = String(localized: "データベースに問題が見つかりました")
        a.informativeText = String(localized: "最新の正常なバックアップから復元しますか？")
        a.addButton(withTitle: String(localized: "復元する"))
        a.addButton(withTitle: String(localized: "そのまま開く"))
        a.addButton(withTitle: String(localized: "キャンセル"))
        switch a.runModal() {
        case .alertFirstButtonReturn: return .restore
        case .alertSecondButtonReturn: return .openAnyway
        default: return .cancel
        }
    }

    enum RestoreFailedChoice { case tryRecover, dismiss }

    static func presentRestoreFailedAlert(bundleURL: URL) -> RestoreFailedChoice {
        let a = NSAlert()
        a.messageText = String(localized: "バックアップから復元できませんでした")
        a.informativeText = String(localized: "利用可能なバックアップが無いか、復元後も問題が残っています。`.recover` で可能な範囲のデータ救出を試せます（完全性は保証されません）。")
        a.addButton(withTitle: String(localized: ".recover で修復を試す"))
        a.addButton(withTitle: String(localized: "バックアップフォルダを表示"))
        a.addButton(withTitle: String(localized: "閉じる"))
        switch a.runModal() {
        case .alertFirstButtonReturn:
            return .tryRecover
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(BackupManager.backupsDir(for: bundleURL))
            return .dismiss
        default:
            return .dismiss
        }
    }

    /// B22: 閉じる時のバックアップ。このセッションで編集があり（change counter 増加）、
    /// quick_check が正常なときだけ 1 世代取得して prune する。閲覧のみ・無編集はスキップ。
    /// 同一セッションで一度だけ実行（terminate と closeBundle の二重呼びをガード）。
    func backupOnCloseIfNeeded() {
        guard !didBackupThisSession else { return }
        guard let db = database, let settings = librarySettings else { return }
        guard settings.backupEnabled else { return }
        let current = BackupManager.changeCounter(of: bundle.databaseURL)
        // 編集なし（counter 不変）ならスキップ。counter 取得失敗時は安全側で取得する。
        if let before = lastChangeCounter, let now = current, before == now { return }
        guard (try? db.quickCheck()) == true else {
            Self.logger.error("B22: skip backup-on-close (quick_check not ok)")
            return
        }
        do {
            try BackupManager.makeBackup(from: db, bundleURL: bundle.url, timestamp: Self.backupTimestamp())
            try BackupManager.prune(in: BackupManager.backupsDir(for: bundle.url), keep: settings.backupGenerations)
            didBackupThisSession = true
        } catch {
            Self.logger.error("B22: backup-on-close failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Opens the bundle: validates structure, opens DB, runs migrations,
    /// loads initial state. Throws if bundle is corrupt.
    func openBundle() throws {
        try bundle.validate()
        // Finder-locked (user-immutable) / read-only libraries can't run migrations
        // (SQLite must write a journal/WAL); surface a clear localized error instead of
        // a cryptic SQLite "unable to open database file" message.
        let fm = FileManager.default
        let dirImmutable = (try? bundle.url.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable) ?? false
        let dbImmutable = (try? bundle.databaseURL.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable) ?? false
        if dirImmutable || dbImmutable
            || !fm.isWritableFile(atPath: bundle.url.path(percentEncoded: false))
            || !fm.isWritableFile(atPath: bundle.databaseURL.path(percentEncoded: false)) {
            throw LibraryOpenError.readOnly(bundle.url)
        }
        let db = try Database.openExisting(at: bundle.databaseURL)
        // Phase 2.8 B22: 開く時の整合性チェック。破損していたらバックアップ復元を提案する
        // （ここではバックアップは取らない。世代取得は閉じる時に編集ありのときのみ）。
        if try !db.quickCheck() {
            switch Self.presentCorruptionAlert() {
            case .restore:
                db.close()
                let ts = Self.backupTimestamp()
                let restored = (try? BackupManager.restoreLatest(
                    bundleURL: bundle.url,
                    databaseFileName: bundle.databaseURL.lastPathComponent,
                    timestamp: ts)) ?? false
                let reopened = try Database.openExisting(at: bundle.databaseURL)
                let reopenedOk = restored && ((try? reopened.quickCheck()) ?? false)
                if !reopenedOk {
                    reopened.close()
                    switch Self.presentRestoreFailedAlert(bundleURL: bundle.url) {
                    case .tryRecover:
                        try attemptRecover()   // 成功時は open まで進めて return、失敗時は throw
                        return
                    case .dismiss:
                        throw LibraryOpenError.cancelledByUser
                    }
                }
                self.lastChangeCounter = BackupManager.changeCounter(of: bundle.databaseURL)
                try reopened.migrate()
                try finishOpening(db: reopened)
                return
            case .openAnyway:
                break   // fall through to migrate (self-responsibility)
            case .cancel:
                db.close()
                throw LibraryOpenError.cancelledByUser
            }
        }
        self.lastChangeCounter = BackupManager.changeCounter(of: bundle.databaseURL)
        try db.migrate()  // ensures latest schema
        try finishOpening(db: db)
    }

    /// migrate 済みの DB を受け取り、state をロードして UI を初期化する。
    /// 通常オープンと B22 復元後オープンの両方から呼ぶ。
    /// G62: テストが in-memory の DB で開けるよう internal にした。
    func finishOpening(db: Database) throws {
        self.favoritesShelfID = try db.ensureFavoritesShelf()
        self.database = db
        self.librarySettings = try LibrarySettings(database: db)
        self.viewMode = self.librarySettings?.viewMode ?? .grid
        self.thumbnailLoader = ThumbnailLoader(bundleURL: bundleURL)
        reloadFavoritesCache()
        self.shelves = try db.fetchAllShelves().filter { $0.kind != "favorites" }
        reloadSidebarCounts()
        // 起動直後に残留 state がないことを保証する (grid 初期クリック複数選択防止)
        self.selectedBookIDs = []
        self.selectedBook = nil
        try refreshDisplayedBooks()
        // B22: セッションガードをリセットし、終了時バックアップ用に自身を登録する。
        self.didBackupThisSession = false
        self.isClosing = false
        Self.activeInstances.add(self)
        // G62（spec §6.1）: 配信中の書庫の一覧へ載せ、名前・施錠・共有の変化でその場で作り直す。
        librarySettings?.onServedIdentityChange = { ServedLibraryPublisher.republish() }
        ServedLibraryPublisher.republish()
        // Phase 4.2d-1: 監視フォルダウォッチャーを起動する。
        reloadFolderWatcher()
        // Phase 4.2c-2: ローカル resume 意図を 1 回だけ消費する。本ライブラリの bundlePath と
        // 一致し、対象 bookID が存在すれば続き確認なしで内蔵ビューアを開く（resumeDirect）。
        // G25b-1r: 消費の判定は bundlePath 一致のみで行い、**本の有無に関わらず必ず 1 回で消費する**。
        // 以前は fetchBook の成否も同じ if let チェーンに入っていたため、対象本が削除済みだと
        // intent が残留した。book.id は AUTOINCREMENT ではなく再利用されうるので、後で同じ id の
        // 別の本が作られると、その本が意図せず resume 対象になる（施錠庫なら解錠直後に開く）。
        if let p = LocalResumeIntent.shared.pending, bundleURL.path == p.bundlePath {
            LocalResumeIntent.shared.pending = nil
            if let row = try? database?.fetchBook(id: p.bookID) {
                // #7: 施錠ライブラリは resumeDirect でロックを迂回しない。未施錠なら即開く。
                // G25b-1r: 施錠なら intent を捨てず保留し、**解錠に成功した時点で** consumePendingResume() が開く
                //（従来は捨てていたため、解錠しても本が開かなかった＝リモート経路との非対称性）。
                if librarySettings?.lockPasswordHash == nil {
                    openBooks([row], resumeDirect: true)
                } else {
                    pendingResumeBookID = p.bookID
                }
            }
        }
        // Phase G39: Finder タグ同期を **1 回だけ・バックグラウンドで**走らせる（spec §1 の契機）。
        // 同期対象が未設定（既定）なら中で即 return する。ここを `await` しないこと ——
        // 庫を開く経路はメインスレッドで、待たせると 12,000 冊の庫で目に見えて固まる。
        //
        // ★ 施錠庫では解錠まで待つ。同じ場所で走る `reloadFolderWatcher()` は解錠前でも動くが、
        // **性質が違う** —— 監視は見るだけなのに対し、**同期は庫のメタデータを Finder タグとして
        // 書き出す**。解錠せずに Finder から中身が見えてしまうのでは、施錠の意味が無い。
        // 解錠時に `markUnlocked` から改めて呼ぶ。
        if !needsUnlock { loadFinderTagSyncSettingAndSyncOnce() }
    }

    /// B23: `.recover` による最終手段の修復。入力＝最新の壊れた本体（library.corrupt-* 優先、
    /// 無ければ library.sqlite）→ 救出 DB を生成・検証 → 正常なら現本体を library.prerecover-* に
    /// 退避して差し替え → migrate → 開く。失敗時は live を変更せず案内のみ。
    func attemptRecover() throws {
        let fm = FileManager.default
        let ts = Self.backupTimestamp()
        let live = bundle.databaseURL
        let input = Self.latestCorruptFile(in: bundle.url) ?? live
        let out = bundle.url.appendingPathComponent("library.recovered-\(ts).sqlite")

        func failAndCleanup() {
            if fm.fileExists(atPath: out.path) { try? fm.removeItem(at: out) }
            Self.presentRecoverFailedAlert(bundleURL: bundle.url)
        }

        let recovered = (try? DatabaseRecovery.recover(from: input, to: out)) ?? false
        guard recovered else { failAndCleanup(); throw LibraryOpenError.cancelledByUser }

        // 救出結果を検証。本の件数も probe が開いている間に読む。
        let probe = try? Database.openExisting(at: out)
        let probeOk = (try? (probe?.quickCheck() ?? false)) ?? false
        let recoveredBooks = (try? (probe?.fetchBookCount() ?? 0)) ?? 0
        probe?.close()
        guard probeOk else { failAndCleanup(); throw LibraryOpenError.cancelledByUser }

        if recoveredBooks == 0 {
            // 救出はできたが本が 0 件。空で置き換えるかをユーザーに確認する。
            switch Self.presentRecoverEmptyAlert() {
            case .keep:
                try? fm.removeItem(at: out)   // 採用しない。live は不変。
                throw LibraryOpenError.cancelledByUser
            case .replace:
                break   // 空でも置き換えて続行
            }
        } else {
            // 件数を提示してから開く（差し替え前に出す。finishOpening 後だとウィンドウ遷移で
            // モーダルが surface しないため）。
            let a = NSAlert()
            a.messageText = String(localized: "修復が完了しました")
            a.informativeText = String(localized: "本 \(recoveredBooks) 件を復元しました。復元できなかったデータがある場合があります。元のファイルは library.prerecover-* に残っています。")
            a.runModal()
        }

        // 差し替え: 現本体を退避（削除しない）→ stale sidecar 除去 → 救出 DB を本体名へ。
        let pre = bundle.url.appendingPathComponent("library.prerecover-\(ts).sqlite")
        if fm.fileExists(atPath: live.path) { try fm.moveItem(at: live, to: pre) }
        for sc in ["\(live.lastPathComponent)-wal", "\(live.lastPathComponent)-shm", "\(live.lastPathComponent)-journal"] {
            let s = bundle.url.appendingPathComponent(sc)
            if fm.fileExists(atPath: s.path) { try fm.removeItem(at: s) }
        }
        try fm.moveItem(at: out, to: live)

        // 開く。
        let db = try Database.openExisting(at: live)
        self.lastChangeCounter = BackupManager.changeCounter(of: live)
        try db.migrate()
        try finishOpening(db: db)
    }

    /// バンドル内の最新 `library.corrupt-*.sqlite` を返す（無ければ nil）。
    static func latestCorruptFile(in bundleURL: URL) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: bundleURL, includingPropertiesForKeys: nil)) ?? []
        return items
            .filter { $0.lastPathComponent.hasPrefix("library.corrupt-") && $0.pathExtension == "sqlite" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .first
    }

    enum RecoverEmptyChoice { case replace, keep }

    static func presentRecoverEmptyAlert() -> RecoverEmptyChoice {
        let a = NSAlert()
        a.messageText = String(localized: "本のデータを復元できませんでした")
        a.informativeText = String(localized: "救出を試みましたが、本のデータは 0 件でした（破損箇所に本の情報が含まれていた可能性があります）。空のライブラリで置き換えますか？ 元の破損ファイルは library.prerecover-* / library.corrupt-* に残ります。")
        a.addButton(withTitle: String(localized: "やめる"))            // first = default
        a.addButton(withTitle: String(localized: "空で置き換える"))
        return a.runModal() == .alertFirstButtonReturn ? .keep : .replace
    }

    static func presentRecoverFailedAlert(bundleURL: URL) {
        let a = NSAlert()
        a.messageText = String(localized: "修復できませんでした")
        a.informativeText = String(localized: "`.recover` でも有効なデータベースを救出できませんでした。復旧手順書（recovery-guide）を参照してください。元のファイルは変更していません。")
        a.addButton(withTitle: String(localized: "バックアップフォルダを表示"))
        a.addButton(withTitle: String(localized: "閉じる"))
        if a.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(BackupManager.backupsDir(for: bundleURL))
        }
    }

    /// G25b-1r: 解錠成功時に呼ぶ。保留していた resume 対象を 1 回だけ消費して最終ページから開く。
    /// self-clear するため、再解錠しても再発火しない。
    func consumePendingResume() {
        // 呼出点は解錠成功ハンドラ 1 箇所のみ、という契約に安全性を依存させない。
        // 未解錠のまま呼ばれても本を開かないことをここで強制する（#7 の多層防御）。
        guard isUnlocked else { return }
        guard let id = pendingResumeBookID else { return }
        pendingResumeBookID = nil
        guard let row = try? database?.fetchBook(id: id) else { return }
        openBooks([row], resumeDirect: true)
    }

    func closeBundle() {
        // G62（spec §6.1）: DB を閉じる（下の `database?.close()`）前に、配信中の書庫の一覧から外す。
        // 閉じ始めた書庫を新しいリクエストに出さない。
        isClosing = true
        librarySettings?.onServedIdentityChange = nil
        ServedLibraryPublisher.republish()
        // G27b 最終レビュー Fix3: 走査中（整合性フルスキャン等）のライブラリを閉じると、DB の
        // queue が nil になり、以後の永続化が全部 `DatabaseError.libraryClosed` で失敗するだけの
        // 空回りになる（FullIntegrityScanner 側で loop-fatal として打ち切るようにしたのが本体の
        // 修正）。ここではそれを待たず、close の入口で該当ライブラリのジョブへ即座に中断信号を
        // 送る ―― マウント問題ではなく「ユーザーが意図的に閉じた」ケースなので、次の冊単位/
        // エントリ単位の isCancelled() チェックで数秒〜数十秒以内に止まる。閉じる操作自体は
        // ジョブの有無に関わらず常に許可する（31 時間規模の走査中は閉じられない、という UX は
        // かえって使いづらい）。close はこの `AppState` の唯一の窓口（GUI の手動クローズも
        // CLI/MCP の `closeLibrary` も `NSWindow.close()` → `.onDisappear` → ここに必ず合流する）
        // なので、ここ 1 箇所で全ての close 経路をカバーできる。
        if let uuid = librarySettings?.libraryUUID {
            Task { await LocalControlController.shared.maintenanceRegistry.cancel(library: uuid) }
        }
        // G37 ③: 先に取り込みへ中断信号を出してから flush する。
        // `flush` はメインを止めうる（① の busyTimeout 導入後は、リモート設定 DB が競合していれば
        // 最大 settingsBusyTimeout 秒まで。本庫側は busyTimeout を持たず短時間で完了する）。
        // その待ち時間を「取り込みが本の境界へ辿り着く猶予」に充てられる（G36 ② で中断協調済み）。
        folderWatcher?.stop()
        folderWatcher = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        acceptedSearchQuery = ""
        searchError = nil
        failedSearch = nil
        // G36 ③: 保留中の設定書き込みを確定させてから DB を閉じる。
        // 閉じた後では `setLibrarySetting` が no-op になり、設定が失われる。
        // **backupOnCloseIfNeeded() より前に置くこと** ―― 後だとバックアップに古い設定が入る。
        librarySettings?.flushPendingWrites()
        watchNotice.dismiss()
        // `finderTagNotice` はここでは触らない ―― 下の stopFinderTagSync() が dismiss() する。
        // G39: 走行中の Finder タグ同期を中断する。
        // **実際に走っているのは `Task.detached` の子**で、親を cancel しても伝播しないため、
        // `stopFinderTagSync()` が子を直接止める（レビューが「中断が効いていない」ことを実測）。
        // 中断は**本の境界**で効く（ボリュームの境界だけでは、ボリューム 1 個の普通の庫で
        // 何も止まらない）。`Database.close()` は queue の参照を落とすだけで
        // 飛行中の処理を壊さないので安全に終わる。
        stopFinderTagSync()
        backupOnCloseIfNeeded()
        database?.close()
        database = nil
        thumbnailLoader = nil
        displayedBooks = []
        sortedDisplayedBooks = []
        updateHasDisplayedBooks()
        shelves = []
        favoritesShelfID = nil
        favoritesBookIDs = []
        selectedBook = nil
        selectedSidebarItem = .library
        librarySettings = nil
        // G25b-1r: 窓を閉じたら解錠状態と保留 resume を落とす（再オープン時は再解錠が必要＝#7 の意図）。
        markUnlocked(hash: nil)
        pendingResumeBookID = nil
        Self.activeInstances.remove(self)
    }

    /// Re-fetches displayedBooks based on current selectedSidebarItem, routing through searchBooks.
    /// G76: 正規表現の検索のエラー（`SearchQueryError`）は外へ投げず `searchError` に文を入れ、
    /// `acceptedSearchQuery` で引き直す。ほかのエラーは今のまま投げる。
    func refreshDisplayedBooks() throws {
        try refreshDisplayedBooks(settling: false)
    }

    /// G76: 正規表現の打ち終わり待ちを始める。明けたときに検索欄が同じ語なら、その語で一覧を引く。
    private func scheduleRegexSearch() {
        let pending = searchQuery
        let sleep = searchDebounceSleep
        searchDebounceTask = Task { [weak self] in
            await sleep(Self.regexSearchDebounce)
            guard !Task.isCancelled, let self, self.searchQuery == pending else { return }
            self.searchDebounceTask = nil
            do { try self.refreshDisplayedBooks(settling: true) } catch { self.error = .unexpected(error) }
        }
    }

    /// G76: 失敗した語と文を覚え、文を出す。
    private func recordSearchFailure(query: String, _ failure: SearchQueryError) {
        let message = failure.localizedMessage
        failedSearch = (query, message)
        searchError = message
    }

    /// G76: 受け付けた語で引く。それも正規表現のエラーなら（データの変化で時間切れなど）"" で引き、受け付けた語を "" に戻す。
    /// 受け付けた語が失敗した語そのものなら試し直さない（MainActor が固まるのは 1 回の引き直しにつき最長 2 回分）。
    private func booksForAcceptedQuery(_ run: (String) throws -> [BookRow], failedQuery: String?) throws -> [BookRow] {
        let accepted = acceptedSearchQuery
        if !accepted.isEmpty, accepted != failedQuery {
            do { return try run(accepted) } catch is SearchQueryError {}
        }
        acceptedSearchQuery = ""
        return try run("")
    }

    private func refreshDisplayedBooks(settling: Bool) throws {
        guard let db = database else { displayedBooks = []; return }
        guard let item = selectedSidebarItem else { displayedBooks = []; return }

        let scope: SidebarScope
        switch item {
        case .library:
            scope = .library
        case .favorites:
            guard let favID = favoritesShelfID else { displayedBooks = []; return }
            scope = .favorites(playlistID: favID)
        case .recent:
            scope = .recent(days: librarySettings?.recentDays ?? 14)
        case .shelf(let id, _, _):
            scope = .shelf(playlistID: id)
        case .smartShelf(let id, _):
            scope = .smartShelf(playlistID: id)
        }

        let filter = librarySettings?.filterState ?? FilterState()
        let browserState = librarySettings?.browserPaneState ?? BrowserPaneState()
        let browserConstraints: [(String, String)] = (librarySettings?.topPaneMode == "browse")
            ? zip(browserState.fields, browserState.selections).compactMap { (field, sel) in
                guard let f = field, let s = sel else { return nil }
                return (f.sqlColumn, s)
            }
            : []
        func run(_ query: String) throws -> [BookRow] {
            try db.searchBooks(query: query, sidebarScope: scope, filter: filter,
                               browserConstraints: browserConstraints, allowsPathSearch: true)
        }
        // G76: 正規表現のエラーはここで受ける（呼び手は約 47 か所。外へは投げない）。
        // 打ち終わり待ちの間と、失敗した語が検索欄に残っている間は、受け付けた語で引く。
        let query = searchQuery
        let books: [BookRow]
        if searchDebounceTask != nil || failedSearch?.query == query {
            books = try booksForAcceptedQuery(run, failedQuery: failedSearch?.query)
        } else {
            do {
                books = try run(query)
                acceptedSearchQuery = query
                searchError = nil
            } catch let failure as SearchQueryError {
                recordSearchFailure(query: query, failure)
                if settling {
                    // 打ち終わりの 1 回: 一覧は受け付けた語のまま（待ちの間の引き直しもそれで引いた）。
                    // 鍵（`booksDataVersion`）を上げず、Browser pane も引き直さない。
                    return
                }
                books = try booksForAcceptedQuery(run, failedQuery: query)
            }
        }
        displayedBooks = books
        booksDataVersion += 1
        reloadSidebarCounts()
        refreshSortedDisplayedBooks()
        refreshDisplayedSelectedBooks()
    }

    /// "ライブラリ" / "最近の項目" の badge 件数を DB から再計算して stored property に格納する。
    /// @Observable のため SwiftUI sidebar の builtInRow は値変化で自動 re-render される。
    /// 失敗時は 0（意図的な握りつぶし — badge は補助情報のため）。
    func reloadSidebarCounts() {
        guard let db = database else {
            libraryBookCount = 0
            recentBookCount = 0
            return
        }
        libraryBookCount = (try? db.fetchBookCount()) ?? 0
        recentBookCount = (try? db.fetchRecentBookCount(days: librarySettings?.recentDays ?? 14)) ?? 0
    }

    /// Switches selected sidebar item, clears selectedBook, clears selection, refreshes displayedBooks.
    func switchTo(_ item: SidebarItem) {
        selectedSidebarItem = item
        selectedBook = nil
        selectedBookIDs = []
        do {
            try refreshDisplayedBooks()
        } catch {
            self.error = .unexpected(error)
        }
    }

    @discardableResult
    func createShelf(name: String) -> Int64? {
        guard let db = database else { return nil }
        do {
            let newID = try db.createUserShelf(title: name)
            self.shelves = try db.fetchAllShelves().filter { $0.kind != "favorites" }
            shelvesContentVersion += 1
            return newID
        } catch {
            self.error = .unexpected(error)
            return nil
        }
    }

    func renameShelf(id: Int64, name: String) {
        guard let db = database else { return }
        do {
            try db.renameShelf(id: id, title: name)
            self.shelves = try db.fetchAllShelves().filter { $0.kind != "favorites" }
            if case .shelf(let sid, _, let k) = selectedSidebarItem, sid == id {
                selectedSidebarItem = .shelf(id: id, name: name, kind: k)
            }
        } catch {
            self.error = .unexpected(error)
        }
    }

    func deleteShelf(id: Int64) {
        guard let db = database else { return }
        do {
            try db.deleteShelf(id: id)
            self.shelves = try db.fetchAllShelves().filter { $0.kind != "favorites" }
            shelvesContentVersion += 1
            if case .shelf(let sid, _, _) = selectedSidebarItem, sid == id {
                switchTo(.library)
            } else if case .smartShelf(let sid, _) = selectedSidebarItem, sid == id {
                switchTo(.library)
            }
        } catch {
            self.error = .unexpected(error)
        }
    }

    @discardableResult
    func createSmartShelf(name: String, conditions: SmartShelfConditions) -> Int64? {
        guard let db = database else { return nil }
        do {
            let newID = try db.createSmartShelf(title: name, conditions: conditions)
            self.shelves = try db.fetchAllShelves().filter { $0.kind != "favorites" }
            shelvesContentVersion += 1
            return newID
        } catch {
            self.error = .unexpected(error)
            return nil
        }
    }

    func updateSmartShelf(id: Int64, name: String, conditions: SmartShelfConditions) {
        guard let db = database else { return }
        do {
            try db.updateSmartShelfConditions(id: id, conditions: conditions)
            try db.renameShelf(id: id, title: name)
            self.shelves = try db.fetchAllShelves().filter { $0.kind != "favorites" }
            shelvesContentVersion += 1
            if case .smartShelf(let sid, _) = selectedSidebarItem, sid == id {
                selectedSidebarItem = .smartShelf(id: id, name: name)
                try refreshDisplayedBooks()
            }
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// サイドバーのバッジ件数。エラー時は 0 を返す（意図的な握りつぶし）。
    func smartShelfBookCount(id: Int64) -> Int {
        guard let db = database else { return 0 }
        return (try? db.countBooks(sidebarScope: .smartShelf(playlistID: id))) ?? 0
    }

    /// 編集用に条件を読む。失敗時 nil（= 条件無しと同義の安全側）。
    func fetchSmartShelfConditions(id: Int64) -> SmartShelfConditions? {
        guard let db = database else { return nil }
        return try? db.fetchSmartShelfConditions(id: id)
    }

    func addBooksToShelf(_ shelfID: Int64, books: [Int]) {
        guard let db = database else { return }
        do {
            try db.appendBooksToShelf(playlistID: shelfID, bookIDs: books)
            try applyShelfMutationSideEffects(shelfID: shelfID, db: db)
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// ドロップ（または「＋」）で取り込んだ本をシェルフへ入れる（PR #4）。
    ///
    /// 新しく取り込んだ本（`addedIDs`）に加え、**既にライブラリにあった本**（`alreadyPresent`）も入れる
    /// ―― シェルフを表示中にドロップしたのは、そのシェルフに入れるつもりの操作だから。
    ///
    /// `shelfID` は呼び出し側が**ドロップした時点で固定した値**を渡す（取り込み中にサイドバーの選択が
    /// 変わっても、選び直した先に入れない）。nil（ライブラリ・スマートシェルフ・最近の項目）や、
    /// 取り込みの間にそのシェルフが削除されていた場合は何もしない。
    ///
    /// - Returns: シェルフへの追加が成功したか（アラートの文言とライブイベントの配信を切り替えるのに使う）。
    ///   書き込みに失敗したら `error` を立てて false を返す。
    @discardableResult
    func addImportedBooks(_ result: BookImporter.ImportResult, toShelf shelfID: Int64?) -> Bool {
        guard let shelfID, let db = database else { return false }
        do {
            let stillExists = try shelfID == favoritesShelfID
                || db.fetchAllShelves().contains { $0.id == shelfID && !$0.isSmart }
            guard stillExists else { return false }
            let existing = try db.bookIDs(forPaths: result.alreadyPresent.map(\.path))
            let ids = result.addedIDs + existing.filter { !result.addedIDs.contains($0) }
            guard !ids.isEmpty else { return false }
            // Not addBooksToShelf: it swallows the error, and the caller's notice claims success.
            try db.appendBooksToShelf(playlistID: shelfID, bookIDs: ids)
            try applyShelfMutationSideEffects(shelfID: shelfID, db: db)
            return true
        } catch {
            self.error = .unexpected(error)
            return false
        }
    }

    /// シェルフから本を一括除外する（FX2 の removeBooksFromShelf wrapper）。
    /// 手動シェルフ専用。お気に入りの場合は favorites cache も更新する。
    func removeBooksFromShelf(_ shelfID: Int64, books: [Int]) {
        guard let db = database, !books.isEmpty else { return }
        do {
            try db.removeBooksFromShelf(playlistID: shelfID, bookIDs: books)
            try applyShelfMutationSideEffects(shelfID: shelfID, db: db)
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// シェルフ内容変更後の共通後処理（favorites cache 更新・現在表示中シェルフの refresh・
    /// shelves キャッシュ再取得・shelvesContentVersion bump）。
    /// addBooksToShelf / removeBooksFromShelf の双方から、DB 変更呼び出し直後に呼ばれる。
    private func applyShelfMutationSideEffects(shelfID: Int64, db: Database) throws {
        if shelfID == favoritesShelfID {
            reloadFavoritesCache()
        }
        // If currently viewing this shelf, refresh
        if case .shelf(let sid, _, _) = selectedSidebarItem, sid == shelfID {
            try refreshDisplayedBooks()
        }
        if case .favorites = selectedSidebarItem, shelfID == favoritesShelfID {
            try refreshDisplayedBooks()
        }
        // Update shelves cache for badge counts
        self.shelves = try db.fetchAllShelves().filter { $0.kind != "favorites" }
        shelvesContentVersion += 1
    }

    /// 手動シェルフ（user/imported、スマートでない）一覧。「シェルフに追加」メニュー用。
    /// drop 先（ConditionalDrop enabled: !isSmart）と同じ集合に揃える。
    /// Favorites は shelves ロード時点で既に除外済み。
    var manualShelves: [PlaylistRow] { shelves.filter { !$0.isSmart } }

    /// 選択中の本を指定手動シェルフに追加。
    func addSelectedBooksToShelf(_ shelfID: Int64) {
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        addBooksToShelf(shelfID, books: ids)
    }

    /// 現在表示中の scope が「本を手動で出し入れできるシェルフ」なら、その shelfID。
    /// 手動シェルフ → その id、お気に入り → favoritesShelfID、それ以外（スマートシェルフ/ライブラリ/最近）→ nil。
    /// FX7: Delete キーの 3択ダイアログ判定に使う。
    var removableShelfID: Int64? {
        switch selectedSidebarItem {
        case .shelf(let id, _, _): return id
        case .favorites: return favoritesShelfID
        default: return nil   // .smartShelf / .library / .recent / nil
        }
    }

    /// 選択中の本を、現在 scope のシェルフ（手動 or お気に入り）から外す。
    /// FX7: 3択ダイアログの非破壊ブランチから呼ぶ。removableShelfID == nil なら no-op。
    func removeSelectedBooksFromRemovableShelf() {
        guard let shelfID = removableShelfID else { return }
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        removeBooksFromShelf(shelfID, books: ids)
    }

    /// removableShelf の表示名（ダイアログ第1ボタン文言用）。
    /// お気に入り→「お気に入りから外す」、手動シェルフ→「シェルフから外す」。
    var removableShelfRemoveButtonTitle: String {
        if case .favorites = selectedSidebarItem { return String(localized: "お気に入りから外す") }
        return String(localized: "シェルフから外す")
    }

    /// "最近の項目" の対象日数を更新する（FX2 A9-UI）。
    /// LibrarySettings.recentDays の didSet が永続化を担う。badge と、現在 "最近の項目"
    /// を表示中なら本リストも更新する。
    func setRecentDays(_ days: Int) {
        librarySettings?.recentDays = days
        reloadSidebarCounts()
        if case .recent = selectedSidebarItem {
            do { try refreshDisplayedBooks() }
            catch { self.error = .unexpected(error) }
        }
    }

    /// 選択中の全 favorites 状態（全部お気に入りなら true）。メニューのラベル/方向決定に使う。
    var allSelectedAreFavorites: Bool {
        !selectedBookIDs.isEmpty && selectedBookIDs.isSubset(of: favoritesBookIDs)
    }

    /// 選択中の本をすべてお気に入りに追加。
    func addSelectedBooksToFavorites() {
        guard let favID = favoritesShelfID else { return }
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        addBooksToShelf(favID, books: ids)
    }

    /// 選択中の本をすべてお気に入りから外す。
    func removeSelectedBooksFromFavorites() {
        guard let favID = favoritesShelfID else { return }
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        removeBooksFromShelf(favID, books: ids)
    }

    // MARK: - Bulk metadata operations

    func setRatingForSelected(_ rating: Int, undoManager: UndoManager? = nil) {
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        var patch = BookPatch()
        patch.rating = rating
        do {
            try applyPatch(bookIDs: ids, patch: patch, undoManager: undoManager)
            refreshSelectedBook()
        } catch {
            self.error = .unexpected(error)
        }
    }

    func setBookTypeForSelected(_ type: Int, undoManager: UndoManager? = nil) {
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        var patch = BookPatch()
        patch.bookType = type
        do {
            try applyPatch(bookIDs: ids, patch: patch, undoManager: undoManager)
            refreshSelectedBook()
        } catch {
            self.error = .unexpected(error)
        }
    }

    func toggleUnreadForSelected(undoManager: UndoManager? = nil) {
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        // Determine toggle direction from first selected book's current state
        let first = displayedBooks.first(where: { ids.contains($0.id) })
        let newValue = first.map { !$0.unseen } ?? true
        var patch = BookPatch()
        patch.unseen = newValue
        do {
            try applyPatch(bookIDs: ids, patch: patch, undoManager: undoManager)
            refreshSelectedBook()
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// Marks a single book as read (sets unseen=false). Called automatically when
    /// the user opens a book via viewer (matches Stackroom behavior).
    func markAsRead(book: BookRow) {
        guard let db = database else { return }
        do {
            try db.markAsRead(bookID: book.id, at: Date())
            try refreshDisplayedBooks()
            refreshSelectedBook()
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// 複数の本を既読にする（`markAsRead(book:)` を 1 冊ずつ呼ぶと、そのたびに一覧を読み直す）。
    func markAsRead(books: [BookRow]) {
        guard let db = database, !books.isEmpty else { return }
        do {
            let now = Date()
            for book in books { try db.markAsRead(bookID: book.id, at: now) }
            try refreshDisplayedBooks()
            refreshSelectedBook()
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// 統一された「本を開く」入口。grid/list の double-click・Enter・コンテキストメニューから呼ぶ。
    /// G54-S2: 内蔵か外部かは**先頭の本の形式**に応じた設定で決める（`ViewerChoice`）。
    /// 画像・アーカイブ・フォルダ・PDF は画像側、EPUB は EPUB 側、動画とテキストは常に外部。
    /// 内蔵で開けなかったときに外部へ落ちるのは従来どおり（`openInBuiltInViewer` の中）。
    /// 複数選択時、内蔵ビューアは先頭 1 冊のみ開く（外部は各冊起動）。
    func openBooks(_ books: [BookRow], resumeDirect: Bool = false) {
        guard let first = books.first else { return }
        let path = first.path ?? ""
        if !path.isEmpty, ViewerChoice.shouldTryBuiltIn(forPath: path, settings: viewerSettings) {
            openInBuiltInViewer(first, resumeDirect: resumeDirect)
            return
        }
        openInExternalViewer(books)
    }

    /// 単一 book を内蔵ビューアで開く。BookContent 化に失敗したら外部にフォールバック。
    private func openInBuiltInViewer(_ book: BookRow, resumeDirect: Bool = false) {
        // Phase 4.2c-2: 「最後に開いた本」を記録する（ローカル）。
        LastReadTracker.shared.record(.local(bundlePath: bundleURL.path, bookID: book.id, title: book.title))
        // D2/D3: TCC 保護フォルダ(~/Downloads 等)は libarchive の低レベル open で黙って拒否され、内蔵で
        // 開けないように見える。非サンドボックスでは narrow プロンプトが出ないため、読めない時は
        // NSOpenPanel で親フォルダを選ばせて powerbox 経由の narrow 許可を得てリトライする（FDA 不要）。
        if let probePath = book.path {
            let probeURL = URL(fileURLWithPath: probePath)
            switch Self.probeReadable(probeURL) {
            case .readable:
                break
            case .noPermission:
                // 存在するが TCC 等で読めない → 親フォルダの narrow 許可を求めてリトライ。
                guard Self.requestFolderAccessAndRecheck(for: probeURL, logger: Self.logger) else { return }
            case .notFound:
                // 移動/削除で不在 → 許可導線ではなく「見つかりません」を明示して中断（V5）。
                Self.presentFileNotFound(probeURL, logger: Self.logger)
                return
            }
        }
        // G48-2b: 全ページ画像の EPUB（漫画）は既存の画像ビューアで開く（見開き・右綴じ・ズームが効く）。
        // テキストを含む本は従来どおり Washi の窓。判定は EPUB を開く必要があるので非同期。
        if (book.path as NSString?)?.pathExtension.lowercased() == "epub" {
            guard let reader = EPUBAdapter.reader, let path = book.path else { openEPUBReader(book, resumeDirect: resumeDirect); return }
            let identity = ViewerIdentity.local(bundlePath: bundleURL.path, bookID: book.id)
            guard ViewerWindowRegistry.shared.beginOpen(identity) else { return }
            Task { @MainActor in
                await self.runLocalImageEPUBOpen(book, reader: reader, path: path, identity: identity, resumeDirect: resumeDirect)
            }
            return
        }
        // G15 V1: dedup 登録。既存窓があれば前面化して抜け、開き中なら無視して抜ける。
        let identity = ViewerIdentity.local(bundlePath: bundleURL.path, bookID: book.id)
        guard ViewerWindowRegistry.shared.beginOpen(identity) else { return }

        let content: BookContent
        do {
            content = try BookContentFactory.make(for: book)
        } catch {
            // Phase 2.6b-2 T-A: make 失敗時にログを残して外部にフォールバックする。
            let bookPath = book.path ?? "(nil)"
            Self.logger.warning("openInBuiltInViewer: BookContentFactory.make failed for bookID=\(book.id, privacy: .public) path=\(bookPath, privacy: .public): \(String(describing: error), privacy: .public) → falling back to external viewer")
            ViewerWindowRegistry.shared.cancelOpen(identity)
            openInExternalViewer([book])
            return
        }
        presentBuiltInViewer(book, content: content, identity: identity, resumeDirect: resumeDirect)
    }

    /// G48-2b: 画像本 EPUB かを判定して、画像本なら画像ビューア、それ以外は EPUB の窓で開く
    /// （`openInBuiltInViewer` の保持されない Task の中身。G74 で試験のため切り出した）。
    /// `identity` は呼び出し元が `beginOpen` 済みであること。
    /// G74: 取り消しは「開けない本」ではない。EPUB の窓へも外部ビューアへも逃がさず、開き中の登録を外してやめる。
    func runLocalImageEPUBOpen(_ book: BookRow, reader: any EPUBReading, path: String,
                               identity: ViewerIdentity, resumeDirect: Bool) async {
        switch await BuiltInOpenSteps.probeImageBook(reader: reader, url: URL(fileURLWithPath: path)) {
        case .imageBook(let handle):
            // Codex P2（G48-2b）: 取り込み時の反映より前に登録された本は綴じ方向が未保存のことがある。
            // その場合だけ EPUB の規定を一度ライブラリへ書き戻す（ビューアは従来どおり
            // 「本の設定 → グローバル既定」を見る。presentBuiltInViewer が行を再取得するので反映される）。
            // 保存済みならユーザーの明示設定を尊重して触らない。
            if book.pageDirection == nil,
               let direction = EPUBPageDirectionMapping.pageDirection(from: handle.readingDirection) {
                try? database?.updatePageDirection(bookID: book.id, direction: direction)
            }
            presentBuiltInViewer(book, content: EPUBImageBookContent(handle: handle), identity: identity, resumeDirect: resumeDirect)
        case .notImageBook:
            ViewerWindowRegistry.shared.cancelOpen(identity)
            openEPUBReader(book, resumeDirect: resumeDirect)
        case .failed(let error):
            // 最終レビュー Important #3: この分岐だけ他と違いログ無しで黙って Washi に落ちていた。
            Self.logger.warning("openInBuiltInViewer: openImageBook failed for bookID=\(book.id, privacy: .public) path=\(path, privacy: .public): \(String(describing: error), privacy: .public) → falling back to the EPUB reader")
            ViewerWindowRegistry.shared.cancelOpen(identity)
            openEPUBReader(book, resumeDirect: resumeDirect)   // 判定に失敗したら従来どおり Washi（そこでも失敗すれば外部へ）
        case .cancelled:
            ViewerWindowRegistry.shared.cancelOpen(identity)
            Self.logger.debug("openInBuiltInViewer: cancelled while probing the EPUB bookID=\(book.id, privacy: .public)")
        }
    }

    /// G48-2b: content 決定後の内蔵ビューア表示処理（zip/PDF/画像 EPUB 共通）。
    /// `identity` は呼び出し元が `beginOpen` 済みであること（本関数は `finishOpen`/`cancelOpen` の
    /// 「開き終える」側だけを担う）。挙動は Step 1 切り出し前の `openInBuiltInViewer` と同一。
    private func presentBuiltInViewer(_ book: BookRow, content: BookContent, identity: ViewerIdentity, resumeDirect: Bool) {
        // Phase 2.6b-2 D3 / 4.1c: per-book page direction を解決。
        // Web リーダー（POST /direction）等で DB の page_direction が更新されている場合があるため、
        // インメモリの book ではなく DB から最新値を読む。失敗時はインメモリ値にフォールバック。
        let resolvedDir: PageDirection
        if let db = database {
            let fresh = try? db.fetchBook(id: book.id)
            resolvedDir = (fresh ?? book).pageDirection ?? viewerSettings.pageDirection
        } else {
            resolvedDir = book.pageDirection ?? viewerSettings.pageDirection
        }
        let options = ViewerOptions(pageDirection: resolvedDir, endOfBookBehavior: viewerSettings.endOfBookBehavior)
        Task { @MainActor in
            await self.runBuiltInViewerOpen(book, content: content, identity: identity, options: options, resumeDirect: resumeDirect)
        }
    }

    /// `presentBuiltInViewer` の保持されない Task の中身（G74 で試験のため切り出した）。
    /// `identity` は呼び出し元が `beginOpen` 済みであること。
    /// G74: 取り消しは「開けない本」ではない。外部ビューアへ逃がさず、窓も出さず、開き中の登録を外してやめる。
    func runBuiltInViewerOpen(_ book: BookRow, content: BookContent, identity: ViewerIdentity,
                              options: ViewerOptions, resumeDirect: Bool) async {
        let pageCount: Int
        // G26: 破損アーカイブは「壊れた位置まで」開くので、そのことを content から一度だけ受け取り、
        // ビューア（通知表示）と下の pages 収束の双方で使う。非 nil ⇔ 打ち切り読み。
        let damageNote: String?
        switch await BuiltInOpenSteps.checkPageCount(of: content) {
        case .ready(let count, let note):
            pageCount = count
            damageNote = note
        case .threw(let error):
            // Phase 2.6b-2 T-A: pageCount throw 時にログを残して外部にフォールバックする。
            let bookPath = book.path ?? "(nil)"
            Self.logger.warning("openInBuiltInViewer: pageCount threw for bookID=\(book.id, privacy: .public) path=\(bookPath, privacy: .public): \(String(describing: error), privacy: .public) → falling back to external viewer")
            ViewerWindowRegistry.shared.cancelOpen(identity)
            openInExternalViewer([book])
            return
        case .noPages:
            // Phase 2.6b-2 T-A: pageCount==0 時にログを残して外部にフォールバックする。
            let bookPath = book.path ?? "(nil)"
            Self.logger.warning("openInBuiltInViewer: pageCount==0 for bookID=\(book.id, privacy: .public) path=\(bookPath, privacy: .public) → falling back to external viewer")
            ViewerWindowRegistry.shared.cancelOpen(identity)
            openInExternalViewer([book])
            return
        case .cancelled:
            ViewerWindowRegistry.shared.cancelOpen(identity)
            Self.logger.debug("openInBuiltInViewer: cancelled while reading the page count bookID=\(book.id, privacy: .public)")
            return
        }

        // G26: DB の pages が実際と食い違っていたら、開いたついでに直す。
        // （`refreshCoverAndPageCount` は再リンク経路からしか呼ばれず、同じパスへの
        //   ファイル差し替えでは走らない。）
        //
        // 最終レビュー Important #2: ページ数は**上で既に await 済みの `pageCount` を使う**。
        // 独立した Task から `content.pageCount` をもう一度取ると、actor は await をまたいで
        // 再入するため 2 本目が `entryNames` の充填前に入り、キャッシュが効かない。結果として
        // 1 冊開くたびに libarchive の全走査／ディレクトリ走査が 2 回走っていた（破損本に限らず
        // 全アーカイブ・全フォルダ本。NAS 上のフォルダ本で最も高くつく）。
        //
        // 最終レビュー Important #1: 打ち切り読み（damageNote 非 nil）から出たページ数は
        // **記録しない**。書くと pages が縮んで「30/30＝読了」に化け、しかも読書位置の
        // クランプ書き戻しと合わさって元の位置が復元不能になる。触らずにおけば、修復後の
        // 次回オープンで正しい値へ収束する。
        if let db = self.database,
           let newPages = TruncatedReadPolicy.pageCountToWrite(
               livePageCount: pageCount, truncated: damageNote != nil) {
            let snapshotPath = book.path
            let bookID = book.id
            Task { [weak self] in
                guard let self else { return }
                guard let latest = try? db.fetchBook(id: bookID),
                      CoverRegen.shouldWritePageCount(snapshotPath: snapshotPath, livePath: latest.path),
                      latest.pages != newPages else { return }
                try? db.updateBookPages(id: bookID, newPages: newPages)
                // 実機 smoke 修正: DB へ書いただけでは displayedBooks/displayedSelectedBooks の
                // in-memory BookRow は古いままで、詳細ペインが復元まで旧ページ数を表示し続けていた。
                // regenerateThumbnail(refreshUI:) と同じ精度で、書込みが起きた（このガードを
                // 通った）ときだけ refreshDisplayedBooks() を呼んで再クエリさせる。
                // refreshDisplayedBooks() 内部で booksDataVersion も bump するので、個別の +1 は
                // 冗長になり削除した（LibraryBrowserView/SidebarView はこちらの bump を引き続き観測する）。
                await MainActor.run { try? self.refreshDisplayedBooks() }
            }
        }

        // 本ごと保存状態をロードして App 層の Resolved 型に変換
        let initialState = Self.resolvedState(for: book, database: self.database)

        let controller = ViewerWindowController(
            content: content,
            book: book,
            pageCount: pageCount,
            options: options,
            initialState: initialState,
            loadNextVolume: { [weak self] cur in
                await self?.resolveVolume(cur, direction: .next)
            },
            loadPrevVolume: { [weak self] cur in
                await self?.resolveVolume(cur, direction: .prev)
            },
            // G26 Codex Important #1: ローカルは第 5 引数（「最初から」の意思表示）を使わない。
            // 打ち切りゲートは controller 側で通過済みで、ここは素直に書くだけの経路のため
            // （リモートは同じ値をサーバへ転送する — RemoteLibraryState 参照）。
            persistState: { [weak self] (b, lastPage, spread, cover, _) in
                guard let self else { return }
                LastReadTracker.shared.record(.local(bundlePath: self.bundleURL.path, bookID: b.id, title: b.title))
                try? self.database?.saveViewerState(
                    bookID: b.id, spreadEnabled: spread, coverOffset: cover, lastPage: lastPage)
            },
            persistPageOverride: { [weak self] (b, page, mode) in
                try? self?.database?.setPageOverride(bookID: b.id, page: page, mode: mode)
            },
            suppressResumeDialog: resumeDirect,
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
        // Phase 2.6b-2 D3: per-book page direction の永続化コールバックを設定する。
        // DB 書き込み後に displayedBooks を更新する。これにより "r" トグル後にページ遷移なしで
        // ウィンドウを閉じた場合でも、次回オープン時に新しい方向が反映される（T1 バグ修正）。
        controller.onSetBookPageDirection = { [weak self] id, dir in
            try? self?.database?.updateBook(id: id, patch: BookPatch(pageDirection: dir))
            try? self?.refreshDisplayedBooks()
            self?.refreshSelectedBook()
        }
        // G54-S3c: 次の巻がテキスト EPUB なら、通常の経路で EPUB の窓を開く（読みかけなら訊く）。
        controller.onOpenInEPUBReader = { [weak self] row in self?.openBooks([row]) }
        // G16 C1: 巻送りでローカルの bookID が変わったら、registry の identity を追従させる
        // （bundle は不変なので bundlePath はそのまま・bookID のみ張り替え）。
        controller.onBookSwapped = { [weak self, weak controller] newBook, pageCount, damaged in
            guard let self, let controller else { return }
            // G48-2b: 「閲覧開始」の既読化は swap 確定後に行う（0 ページ中断で既読にならない）。
            self.markVolumeAsReadAndReflect(bookID: newBook.id)
            let newIdentity = ViewerIdentity.local(bundlePath: self.bundleURL.path, bookID: newBook.id)
            ViewerWindowRegistry.shared.reidentify(to: newIdentity, controller: controller)
            // G26 fix round 2: 巻送り経路は openInBuiltInViewer を通らないため上の pages 収束は
            // 効かない。ここでも同じガード（shouldWritePageCount・latest.pages != live）で
            // pages を収束させる。pageCount は performSwap が既に await 済みなので再取得しない。
            // 最終レビュー Important #1: 打ち切り読みなら初回オープンと同様に何も書かない
            // （`damaged` は performSwap が新 content の damageNote から解決して渡す）。
            if let db = self.database,
               let newPages = TruncatedReadPolicy.pageCountToWrite(
                   livePageCount: pageCount, truncated: damaged) {
                let snapshotPath = newBook.path
                Task { [weak self] in
                    guard let self else { return }
                    guard let latest = try? db.fetchBook(id: newBook.id),
                          CoverRegen.shouldWritePageCount(snapshotPath: snapshotPath, livePath: latest.path),
                          latest.pages != newPages else { return }
                    try? db.updateBookPages(id: newBook.id, newPages: newPages)
                    // 実機 smoke 修正: openInBuiltInViewer 側と同じ理由で refreshDisplayedBooks() を
                    // 呼ぶ（このガードを通って実際に書き込みが起きたときだけ）。booksDataVersion は
                    // refreshDisplayedBooks() 内部で bump されるため個別の +1 は削除した。
                    await MainActor.run { try? self.refreshDisplayedBooks() }
                }
            }
        }
        ViewerWindowRegistry.shared.finishOpen(identity, controller: controller)
        controller.present()
        self.markAsRead(book: book)
    }

    /// G48-2: EPUB は契約 `EPUBAdapter.renderer` の窓で開く。未登録なら外部ビューアにフォールバック。
    /// G54-S3c: reader の用意（`prepareEPUBReader`）と窓の組み立てを分け、前者を巻送りでも使う。
    private func openEPUBReader(_ book: BookRow, resumeDirect: Bool = false) {
        guard EPUBAdapter.renderer != nil, let path = book.path else { openInExternalViewer([book]); return }
        let identity = ViewerIdentity.local(bundlePath: bundleURL.path, bookID: book.id)
        guard ViewerWindowRegistry.shared.beginOpen(identity) else { return }
        Task { @MainActor in
            await self.runEPUBReaderOpen(book, path: path, identity: identity, resumeDirect: resumeDirect) {
                try await self.prepareEPUBReader(book)
            }
        }
    }

    /// `openEPUBReader` の保持されない Task の中身（G74 で試験のため切り出した。reader の用意は `prepare` で差し替えられる）。
    /// `identity` は呼び出し元が `beginOpen` 済みであること。
    /// G72 N9 (3) / G74: 取り消し（用意ができた後の取り消しも含む）は「開けない本」ではない。外部ビューアへ逃がさず、
    /// 窓も出さず、エラーも出さずに、開き中の登録を外してやめる。
    func runEPUBReaderOpen(_ book: BookRow, path: String, identity: ViewerIdentity, resumeDirect: Bool,
                           prepare: () async throws -> EPUBReaderWindowController.PreparedBook) async {
        switch await BuiltInOpenSteps.prepareReader(prepare) {
        case .ready(let prepared):
            let controller = EPUBReaderWindowController(prepared: prepared, suppressResumeDialog: resumeDirect)
            wireEPUBWindow(controller)
            ViewerWindowRegistry.shared.finishOpen(identity, controller: controller)
            controller.present()
            markAsRead(book: book)   // 画像本と同じ: 開いたら unseen=0・play_date=now
        case .cancelled:
            ViewerWindowRegistry.shared.cancelOpen(identity)
            Self.logger.debug("openEPUBReader: cancelled bookID=\(book.id, privacy: .public)")
        case .failed(let error):
            // G48-2 最終レビュー B: 以前（画像本の BookContentFactory.make と同じ作法）は
            // 内蔵での開封に失敗すると外部ビューアへフォールバックしていた。ここで
            // self.error を出すだけにすると、以前は開けていたケース（renderer 側の
            // 一時的な失敗等）でも本が一切開けなくなる。ログに理由を残した上で
            // 外部ビューアへフォールバックする。
            ViewerWindowRegistry.shared.cancelOpen(identity)
            Self.logger.warning("openEPUBReader: makeReaderView failed for bookID=\(book.id, privacy: .public) path=\(path, privacy: .public): \(error.localizedDescription, privacy: .public) → falling back to external viewer")
            openInExternalViewer([book])
        }
    }

    /// G54-S3c: EPUB の reader を用意する（窓には載せない）。開く経路と巻送りの両方で使う。
    private func prepareEPUBReader(_ book: BookRow) async throws -> EPUBReaderWindowController.PreparedBook {
        guard let renderer = EPUBAdapter.renderer, let path = book.path else {
            throw EPUBAdapterError.cannotOpen("EPUB renderer or path unavailable")
        }
        let saved = (try? database?.loadViewerState(bookID: book.id))?.epubLocatorJSON
            .flatMap { try? JSONDecoder().decode(EPUBLocatorValue.self, from: Data($0.utf8)) }
        let reader = try await renderer.makeReaderView(url: URL(fileURLWithPath: path), at: saved)
        let bookID = book.id
        return EPUBReaderWindowController.PreparedBook(
            book: book, reader: reader, resumeLocator: saved,
            persist: { [weak self] loc in
                guard let self, let data = try? JSONEncoder().encode(loc) else { return }
                try? self.database?.updateEPUBLocator(bookID: bookID, json: String(decoding: data, as: UTF8.self))
            })
    }

    /// G54-S3c: EPUB の窓の巻送り・閉じる処理を配線する（文字倍率と配色は窓が当てる）。
    private func wireEPUBWindow(_ controller: EPUBReaderWindowController) {
        controller.resolveSibling = { [weak self] cur, dir in
            await self?.resolveEPUBSibling(cur, direction: dir) ?? .noSibling
        }
        // G54-S3c（spec §4.2）: 巻送りで開き直すときも、読みかけなら訊く（resumeDirect を付けない）。
        controller.openSibling = { [weak self] row in self?.openBooks([row]) }
        controller.onBookSwapped = { [weak self, weak controller] newBook in
            guard let self, let controller else { return }
            LastReadTracker.shared.record(.local(bundlePath: self.bundleURL.path, bookID: newBook.id, title: newBook.title))
            // 画像ビューアの巻送りと同じ: 一覧の該当行だけをその場で既読にする（G34b）。
            self.markVolumeAsReadAndReflect(bookID: newBook.id)
            ViewerWindowRegistry.shared.reidentify(
                to: .local(bundlePath: self.bundleURL.path, bookID: newBook.id), controller: controller)
        }
        controller.onClose = { [weak controller] in
            guard let controller else { return }
            ViewerWindowRegistry.shared.unregister(controller: controller)
        }
    }

    /// G54-S3c: EPUB の窓の次（前）の巻。テキスト EPUB なら reader まで用意して返す（同じ窓で差し替える）。
    /// それ以外、または読めないファイル（TCC 等）は開き直す — 通常の経路には親フォルダの許可を求める導線がある。
    private func resolveEPUBSibling(_ cur: BookRow, direction: EPUBReaderWindowController.SiblingDirection)
        async -> EPUBReaderWindowController.SiblingResolution {
        guard let db = database else { return .noSibling }
        let sibling: BookRow?
        switch direction {
        case .next: sibling = try? db.nextVolumeInSeries(after: cur)
        case .prev: sibling = try? db.prevVolumeInSeries(before: cur)
        }
        guard let sibling else { return .noSibling }
        guard let path = sibling.path else { return .reopen(sibling) }
        // G54-S3e（spec §2.1-4）: ファイルが無いときだけ今の本のまま。読めない（TCC 等）は開き直して許可の導線へ。
        switch VolumeHandover.epubWindowPrecheck(Self.probeReadable(URL(fileURLWithPath: path))) {
        case .stay:
            Self.logger.warning("resolveEPUBSibling: sibling file missing bookID=\(sibling.id, privacy: .public)")
            return .failed
        case .reopen:
            return .reopen(sibling)
        case .probeKind:
            break
        }
        guard EPUBAdapter.renderer != nil else { return .reopen(sibling) }
        let kind = await SiblingVolumeKind.probeLocal(path: path, reader: EPUBAdapter.reader).kind
        // G74: 判定の途中で取り消されると、`probeLocal` は確かめられなかった .epub を `.textEPUB` として返す。
        // そのまま進めると EPUB の reader を用意し始めるので、取り消しならここでやめる。
        if Task.isCancelled { return .cancelled }
        guard kind == .textEPUB else { return .reopen(sibling) }
        do {
            let prepared = try await prepareEPUBReader(sibling)
            if Task.isCancelled {
                prepared.reader.tearDown()
                return .cancelled
            }
            return .swapIn(prepared)
        } catch where Cancellation.isCancellation(error) || Task.isCancelled {
            // G72 N9 (3) / G74: 取り消しは失敗の表示（「次の巻を開けません」）にしない。
            return .cancelled
        } catch {
            Self.logger.warning("resolveEPUBSibling: makeReaderView failed for bookID=\(sibling.id, privacy: .public): \(String(describing: error), privacy: .public)")
            return .failed
        }
    }

    /// 巻送りで開いた本を既読にし、**一覧の該当行だけをその場で書き換える**（G34b）。
    ///
    /// ## なぜ `refreshDisplayedBooks()` を呼ばないのか
    ///
    /// 元の実装はここで DB だけを更新し、一覧には一切触れていなかった
    /// （「背景ライブラリ window の displayedBooks/選択を巻送りごとに揺らさない」）。
    /// その意図は正しい: 再取得すると `searchBooks` が走って**並び替えとフィルタが再適用される**ため、
    /// 「読んだ日」降順で並べているとその本が巻送りのたびに先頭へジャンプし、
    /// 「未読のみ」表示だと読み始めた瞬間に一覧から消える。
    ///
    /// 一方で、DB だけ更新して一覧を放置すると**ブラウザを開き直すまで既読マークと
    /// 「読んだ日」が変わらない**（ユーザー報告の症状）。最初に本を開く経路
    /// （`markAsRead(book:)`）は `refreshDisplayedBooks()` まで呼ぶため即反映しており、
    /// 「最初の 1 冊は反映されるのに巻送りした本は反映されない」という非対称になっていた。
    ///
    /// そこで、外部変更（`handleExternalBookChange`）と**同じ行内更新の仕組みを共有する**。
    /// 唯一違うのは `allowResort: false`（下記 `applyFreshBooks` 参照）。
    ///
    /// ★ **反映先は `displayedBooks` だけではない。** グリッドが描画するのは
    /// `sortedDisplayedBooks` で、リストはさらに行の信号（`bookListChanges`）を見ている（G62）。
    /// 初版は `displayedBooks` だけを書き換えて「直った」としたが、実機では一切反映されず
    /// smoke B1 が NG になった。だからここは自前で配列を触らず `applyFreshBooks` に委ねる。
    ///
    /// `booksDataVersion` は bump しない ―― あれは `LibraryBrowserView` の facet キャッシュキーに
    /// 入っており、bump すると巻送りのたびに facet が再計算される。
    ///
    /// - Parameter date: DB へ書く読書日時。一覧へは**書き込んだ DB から読み直した値**を
    ///   反映するので、保存値と表示が食い違わない。
    func markVolumeAsReadAndReflect(bookID: Int, at date: Date = Date()) {
        guard let db = database else { return }
        try? db.markAsRead(bookID: bookID, at: date)

        // 一覧に居ない本のこともある（「未読のみ」表示・シェルフ・検索中など）。
        // `applyFreshBooks` は該当行が無ければ配列に触らない（勝手に足さない）。
        if let fresh = try? db.fetchBook(id: bookID) {
            applyFreshBooks([fresh], allowResort: false)
        }
        // 未読バッジは件数が変わるので更新する。一覧の並びには触れない。
        reloadSidebarCounts()
    }

    enum VolumeDirection { case next, prev }

    /// 次/前の巻を解決する。content 化に失敗したら nil。
    /// G54-S3c: 次の巻がテキスト EPUB なら `.openInEPUBReader`（画像ビューアでは 0 ページになって止まっていた）。
    /// 画像本 EPUB は判定で開いた handle をそのまま使う（同じ本を 2 回開かない）。
    /// G74: 試験のため internal にし、判定に使う EPUB の読み手（既定は `EPUBAdapter.reader`）を差し替えられるようにした。
    func resolveVolume(_ cur: BookRow, direction: VolumeDirection,
                       reader: (any EPUBReading)? = EPUBAdapter.reader) async -> VolumeLoad? {
        guard let db = database else { return nil }
        let sibling: BookRow?
        switch direction {
        case .next: sibling = try? db.nextVolumeInSeries(after: cur)
        case .prev: sibling = try? db.prevVolumeInSeries(before: cur)
        }
        guard let next = sibling else { return nil }
        // G54-S3e（spec §2.1-2）: ファイルが無ければ窓を閉じずに留まる（開けなかった .epub はテキスト扱いになり、
        // 窓を閉じてから「見つかりません」になっていた）。読めない（TCC 等）は今のまま許可の導線へ引き渡す。
        if let path = next.path,
           case .unavailable(let note) = VolumeHandover.imageViewerPrecheck(
               Self.probeReadable(URL(fileURLWithPath: path)), forward: direction == .next) {
            return .unavailable(note: note)
        }
        let probe = await SiblingVolumeKind.probeLocal(path: next.path, reader: reader)
        // G74 Task 4 レビュー: 判定の途中で取り消されると、`probeLocal` は確かめられなかった .epub を
        // `.textEPUB` として返す。そのまま `.openInEPUBReader` を返すと、画像ビューアを閉じて EPUB の窓を開いてしまう
        // （取り消しの後に窓が開く）。取り消しなら何もせず今の巻に留まる。
        if Task.isCancelled { return .cancelled }
        if probe.kind == .textEPUB { return .openInEPUBReader(next) }
        guard let content = try? SiblingVolumeKind.content(
            reusing: probe.imageBook, orMake: { try BookContentFactory.make(for: next) }) else { return nil }
        // 巻送りで開く本も Stackroom 同様「閲覧開始」とみなし unseen=0 + play_date=now を更新する（D9）。
        // G48-2b: ただし実際に既読化するのは swap が確定した後（`onBookSwapped`）。
        // `BookContentFactory.make` は任意の .epub 兄弟に対して同期的に成功するため、ここで
        // 呼ぶと performSwap の 0 ページガードで中断された巻まで既読になってしまう。
        let state = Self.resolvedState(for: next, database: db)
        return .swap(NextVolume(content: content, book: next, state: state))
    }

    /// 本ごとの保存状態を読み、raw mode int → PageLayoutOverride に変換した ResolvedViewerState を返す。
    /// Phase 2.6b-2 T5: 本ごとの見開き設定が未保存（book_viewer_state 行なし）の場合は
    /// ViewerSettings.shared.spreadByDefault をデフォルト値として使用する。
    /// 明示的に保存された行がある場合はその spreadEnabled をそのまま使う（ユーザーの明示設定を尊重）。
    ///
    /// G17 T6a: 行の存在（hasPersistedState）だけでは「ユーザーが spread を明示設定した」ことの
    /// 証拠にならない — Web リーダーの progress writeback（`updateLastPage`）も行を作るが
    /// spread には一切触れず、SQLite の DEFAULT（spread_enabled=0）が入るだけ。これを信用すると
    /// Web で読んだ本がネイティブでは常に単ページ表示に見えるリークになる。よって
    /// `spread_explicit == true`（ネイティブの明示 `saveViewerState` で立つ）のときだけ
    /// DB の spreadEnabled を信用し、それ以外は spreadByDefault にフォールバックする。
    private static func resolvedState(for book: BookRow, database: Database?) -> ResolvedViewerState {
        guard let db = database, let stored = try? db.loadViewerState(bookID: book.id) else {
            // database が nil または throws: spreadByDefault をグローバルデフォルトとして使用。
            let defaultSpread = ViewerSettings.shared.spreadByDefault
            return ResolvedViewerState(spreadEnabled: defaultSpread, coverOffset: true, lastPage: 0, overrides: [:])
        }
        var overrides: [Int: PageLayoutOverride] = [:]
        for (page, mode) in stored.overrides {
            if let ov = PageLayoutOverride(rawValue: mode) { overrides[page] = ov }
        }
        // G17 T6a: spread_explicit == false（行なし、または progress-only 行）の場合は
        // spreadByDefault をグローバルデフォルトとして使用する。
        // spread_explicit == true の場合のみ保存済み spreadEnabled を使う（'d' キーで設定した値を尊重）。
        let spreadEnabled = stored.spreadExplicit ? stored.spreadEnabled : ViewerSettings.shared.spreadByDefault
        return ResolvedViewerState(
            spreadEnabled: spreadEnabled,
            coverOffset: stored.coverOffset,
            lastPage: stored.lastPage,
            overrides: overrides
        )
    }

    /// ファイルアクセスの3状態判定結果（G54-S3e: 実体は AppCore の `FileReadProbe`）。
    typealias ReadProbe = FileReadProbe

    /// ファイルの実アクセスを試み、可読/不在/権限不足を判別する（G54-S3e: 実体は `FileReadProbe.check`）。
    static func probeReadable(_ url: URL) -> ReadProbe { FileReadProbe.check(url) }

    /// ファイルが読めるか（TCC 含む実アクセスで判定）。既存呼び出し互換のラッパ。
    static func fileIsReadable(_ url: URL) -> Bool { probeReadable(url) == .readable }

    /// 読めない時: 親フォルダを NSOpenPanel で選ばせて narrow 許可を得る→再チェック。
    /// 許可が取れて読めるようになったら true、キャンセル/失敗なら false（呼び出し側は開かず return）。
    @MainActor
    static func requestFolderAccessAndRecheck(for fileURL: URL, logger: Logger) -> Bool {
        logger.warning("openInBuiltInViewer: not readable, prompting for folder access: \(fileURL.path, privacy: .public)")
        let alert = NSAlert()
        alert.messageText = String(localized: "本を開けませんでした")
        alert.informativeText = String(localized: "このフォルダへのアクセス許可が必要です。「アクセスを許可…」を押して、この本があるフォルダを選択してください。")
        alert.addButton(withTitle: String(localized: "アクセスを許可…"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = fileURL.deletingLastPathComponent()
        panel.message = String(localized: "この本があるフォルダを選んでアクセスを許可してください。")
        panel.prompt = String(localized: "許可")
        guard panel.runModal() == .OK else { return false }
        if fileIsReadable(fileURL) { return true }
        let e2 = NSAlert()
        e2.messageText = String(localized: "本を開けませんでした")
        e2.informativeText = String(localized: "選択したフォルダではこのファイルにアクセスできませんでした。ファイルのある親フォルダを選び直してください。")
        e2.runModal()
        return false
    }

    /// ファイル不在（移動/削除）を明示するアラート。許可導線は出さない（V5）。
    @MainActor
    static func presentFileNotFound(_ fileURL: URL, logger: Logger) {
        logger.warning("openInBuiltInViewer: file not found (moved/deleted): \(fileURL.path, privacy: .public)")
        let alert = NSAlert()
        alert.messageText = String(localized: "ファイルが見つかりません")
        alert.informativeText = String(localized: "この本のファイルが移動または削除された可能性があります。ファイルを元の場所に戻すか、「再リンク」してください。")
        alert.runModal()
    }

    /// 選択 books を外部ビューアで起動（従来挙動）。
    /// G60: 「StackNest と読書位置を同期する」が ON で画像を外部ビューアで開く設定なら、画像の本は
    /// 参照ファイルで渡す（`openInExternalViewerSyncing`）。1 冊もそうならなければ従来どおり同期的に開く。
    private func openInExternalViewer(_ books: [BookRow]) {
        // Phase 4.2c-2: 「最後に開いた本」を記録する（外部ビューア経路は先頭の本を採用）。
        if let book = books.first {
            viewerHandoff.recordLastRead(.local(bundlePath: bundleURL.path, bookID: book.id, title: book.title))
        }
        guard books.contains(where: { opensByReference($0) }) else {
            for book in books {
                if let err = HelperLauncher.open(book: book, settings: viewerSettings) {
                    self.error = err
                    break
                }
                markAsRead(book: book)
            }
            return
        }
        Task { @MainActor in await self.openInExternalViewerSyncing(books) }
    }

    /// G60: 参照ファイルで渡す本か（1 冊ずつ判定する。複数選択に動画などが混ざってもよい）。
    private func opensByReference(_ book: BookRow) -> Bool {
        referenceViewer(for: book) != nil
    }

    /// G60 v3: 参照ファイルを渡す外部ビューア。渡さない本・未対応のアプリなら nil。
    /// ビューアが未設定・実在しない・`StackNestViewerSupport` が無いなら、トークンを出さずに従来の開き方
    /// （未設定ならその失敗を報告する）へ。
    func referenceViewer(for book: BookRow) -> ReferenceViewer? {
        guard ExternalViewerSyncRouting.localOpensByReference(
            path: book.path ?? "",
            useBuiltInImageViewer: viewerSettings.useBuiltInImageViewer,
            syncEnabled: viewerSettings.syncsReadingPositionWithExternalViewer) else { return nil }
        return HelperLauncher.referenceViewer(bookPath: book.path ?? "", settings: viewerSettings)
    }

    /// G60: 画像の本は参照ファイルで、それ以外はファイルで、順に外部ビューアへ渡す。
    /// 参照ファイルで渡せなかった本はファイルで開き、理由を書庫の窓のお知らせ（`watchNotice` を共用）に出す。
    /// G64: 足した拡張子の本は、StackNest が読めるときだけ参照ファイルで渡す（読めなければ鍵もお知らせも出さず、
    /// ファイルのまま開く＝G60 v3 の「未対応のアプリ」と同じ静かな扱い）。標準の拡張子では確かめない。
    ///
    /// 参照ファイルで渡す本は、先に用意（ページ数・鍵・参照ファイルの中身）してから、ビューアごとに **1 回の `open`**
    /// でまとめて渡す（`ExternalViewerHandoff.deliver`）。1 冊ずつ `open` すると、渡す間に次の本の書庫を読むぶん間が空き、
    /// ビューアには別々の「開く」として届くので、Finder で複数を選んで開いたときのように 1 回の選択として扱えない。
    /// ファイルで開く本（動画など・渡せなかった本）は、これまでどおり 1 冊ずつその場で開く。用意に時間がかかる
    /// （ネットワークの書庫など）ときは、`handoffBatchBudget` ごとにそれまでの本を先に渡す（最初の本が開くまで、選んだ
    /// 全部の本の用意を待たせない）。
    func openInExternalViewerSyncing(_ books: [BookRow]) async {
        let userExtensions = self.userExtensions()
        // この 1 回の受け渡し（ユーザーの選択 1 回）の印。「読み込んでいません」のお知らせを、この選択で読まれなかった本で
        // まとめ、同じ選択のほかの本が読まれても消さないため（`presentViewerDidNotLoad`）。用意できた本は 2 秒ごと・
        // 200 冊ごとに別々の `open` で渡しうるが、印は選択 1 回につき 1 つなので、お知らせも選択 1 回につき 1 つになる。
        let handoff = UUID()
        // 用意できた本をビューアごとにまとめ、まとめて渡す係（`handoffBatchBudget` を過ぎたら、次の本の用意を待たずに渡す）。
        // 渡した本は、渡したその場で既読にする（まとめて渡した本は 1 回の書き込みで）。全部の本を扱い終えるまで待つと、
        // 待つ間に窓を閉じたとき、もう渡した本が未読のまま残る（統合ブランチの最終レビュー A）。
        let batcher = HandoffBatcher(budget: handoffBatchBudget) { [weak self] batches in
            guard let self else { return ([], false) }
            let result = self.deliverHandoffBatches(batches)
            self.markAsRead(books: result.opened)
            return result
        }
        bookLoop: for (position, book) in books.enumerated() {
            // 窓を閉じた（ライブラリの配信が止まった）・渡す途中で止まったら、残りの本は扱わない（2 回目のレビュー M-C）。
            // 本の用意を待つ間にもそうなりうるので、待つたびに見直す（最終レビュー C: 待っていた本を開かない）。
            if handoffInterrupted(batcher) { break }
            if let viewer = referenceViewer(for: book) {
                let servesPages = await servesPagesByReference(book, userExtensions: userExtensions)
                if handoffInterrupted(batcher) { break }
                if servesPages {
                    let result = await prepareHandOffToExternalViewer(book, viewer: viewer, handoff: handoff,
                                                                      position: position, userExtensions: userExtensions)
                    if handoffInterrupted(batcher) { break }
                    switch result {
                    case .success(let prepared):
                        batcher.add(book, prepared, viewer: viewer)   // 既読にするのは渡せた後（上の閉包）
                    case .failure(let failure):
                        if failure == .libraryLocked {
                            presentLockedHandoff(failure)
                            break bookLoop
                        }
                        // G74 最終レビュー: 取り消しは何もしない（ファイルで開かない・理由も出さない）。この経路は
                        // `beginOpen` を通らないので、外す「開き中」も無い。
                        if failure == .cancelled {
                            Self.logger.debug("openInExternalViewerSyncing: cancelled bookID=\(book.id, privacy: .public)")
                            if Task.isCancelled { break bookLoop }
                            continue
                        }
                        guard openFileAfterFailedHandoff(book, failure: failure) else { break bookLoop }
                        markAsRead(book: book)
                    }
                    continue
                }
            }
            if let err = HelperLauncher.open(book: book, settings: viewerSettings) {
                self.error = err
                break
            }
            markAsRead(book: book)
        }
        // 止まる前に用意できた本は渡す（1 冊ずつ渡していたときも、止まる前の本は開いていた。窓を閉じていれば、渡す直前の
        // 確かめ直しが断る）。
        // G74 最終レビュー: 取り消されたなら、まだ渡していない本も渡さない（取り消した後に外部ビューアを開かない）。
        if Task.isCancelled {
            batcher.discard()
        } else {
            batcher.finish()
        }
    }

    /// 複数の本を渡す途中で、残りの本を扱わないか: 窓を閉じた（ライブラリの配信が止まった）・渡す途中で止まった（施錠に
    /// 気づいた・ファイルを開けなかった）。
    private func handoffInterrupted(_ batcher: HandoffBatcher) -> Bool {
        // G74 最終レビュー: 取り消されたら残りの本も扱わない（取り消された判定のままファイルで開かない）。
        isClosing || database == nil || batcher.stopped || Task.isCancelled
    }

    /// 1 回の `open` にまとめて渡す、同じビューアへの本（選んだ順）。
    fileprivate struct HandoffBatch {
        let viewer: ReferenceViewer
        var items: [(book: BookRow, prepared: ExternalViewerHandoff.PreparedHandoff)]
    }

    /// 用意できた本をビューアごとにまとめ、まとめて渡す係（`openInExternalViewerSyncing`）。最初の本を加えてから `budget` が
    /// 過ぎたら、そのとき次の本の用意を待っていても渡す（タイマー）。以前は用意が済んだときにだけ時間を見たので、1 冊目がすぐ
    /// 用意できても、2 冊目の用意（ネットワークの書庫で数十秒）が終わるまで 1 冊目も待った（2 回目のレビュー M-D）。
    @MainActor
    fileprivate final class HandoffBatcher {
        private(set) var stopped = false
        private var batches: [HandoffBatch] = []
        private var startedAt: ContinuousClock.Instant?
        private var timer: Task<Void, Never>?
        private let budget: Duration
        private let deliver: ([HandoffBatch]) -> (opened: [BookRow], canContinue: Bool)

        init(budget: Duration, deliver: @escaping ([HandoffBatch]) -> (opened: [BookRow], canContinue: Bool)) {
            self.budget = budget
            self.deliver = deliver
        }

        /// 止まった後に来た本は加えない（渡さない）。
        func add(_ book: BookRow, _ prepared: ExternalViewerHandoff.PreparedHandoff, viewer: ReferenceViewer) {
            guard !stopped else { return }
            if let index = batches.firstIndex(where: { $0.viewer.isSameApp(as: viewer) }) {
                batches[index].items.append((book, prepared))
            } else {
                batches.append(HandoffBatch(viewer: viewer, items: [(book, prepared)]))
            }
            let started = startedAt ?? .now
            startedAt = started
            if ContinuousClock.now - started >= budget {
                flush()
            } else if timer == nil {
                let remaining = budget - (ContinuousClock.now - started)
                timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: remaining)
                    guard !Task.isCancelled else { return }
                    self?.flush()
                }
            }
        }

        /// まとめていた本を今渡す。
        func flush() {
            timer?.cancel()
            timer = nil
            startedAt = nil
            guard !batches.isEmpty else { return }
            let ready = batches
            batches = []
            if !deliver(ready).canContinue { stopped = true }
        }

        /// 終わり: 残りを渡す（タイマーは止める）。
        func finish() { flush() }

        /// G74 最終レビュー: 取り消し。まだ渡していない本は渡さず、この後に来た本も加えない（タイマーも止める）。
        func discard() {
            timer?.cancel()
            timer = nil
            startedAt = nil
            batches = []
            stopped = true
        }
    }

    /// 用意した本をビューアごとに渡す。渡せなかった本はファイルのまま開く。施錠に気づいたら（用意の後に施錠された）その本は
    /// ファイルでも開かない。開けた本と、続けてよいか（施錠・ファイルを開けなかったら false）を返す。止まったビューアの組の中は、
    /// もう渡した本を既読にするため最後まで見る（ファイルで開き直すのは、止まるまでの本だけ）。止まった後のビューアの組は
    /// 渡さない（最終レビュー C）。
    fileprivate func deliverHandoffBatches(_ batches: [HandoffBatch]) -> (opened: [BookRow], canContinue: Bool) {
        var opened: [BookRow] = []
        var canContinue = true
        for batch in batches {
            guard canContinue else { break }
            let failures = viewerHandoff.deliver(batch.items.map(\.prepared), viewer: batch.viewer, settings: viewerSettings)
            for (item, failure) in zip(batch.items, failures) {
                guard let failure else {
                    opened.append(item.book)
                    continue
                }
                guard canContinue else { continue }
                if failure == .libraryLocked {
                    presentLockedHandoff(failure)
                    canContinue = false
                } else if openFileAfterFailedHandoff(item.book, failure: failure) {
                    opened.append(item.book)
                } else {
                    canContinue = false
                }
            }
        }
        return (opened, canContinue)
    }

    /// 施錠庫は何も開かない（生のファイルにも逃がさない）。ロックの状態を読み直し、解錠シートの出る状態にして、
    /// 解錠後にもう一度開いてもらう。
    private func presentLockedHandoff(_ failure: ExternalViewerHandoff.Failure) {
        librarySettings?.reloadLockSettings()
        watchNotice.present(Notice(kind: .warning, text: failure.reason))
    }

    /// 参照ファイルで渡せなかった本を、理由を知らせてからファイルのまま開く。開けなければ（`error` を立てて）false。
    private func openFileAfterFailedHandoff(_ book: BookRow, failure: ExternalViewerHandoff.Failure) -> Bool {
        watchNotice.present(Notice(
            kind: .warning,
            text: String(localized: "読書位置を同期できなかったため、ファイルをそのまま外部ビューアで開きました（\(failure.reason)）")))
        if let err = HelperLauncher.open(book: book, settings: viewerSettings) {
            self.error = err
            return false
        }
        return true
    }

    /// G64: 参照ファイルで渡してよいか。足した拡張子の本だけ、ページとして読めるかを確かめる
    /// （読めない本を渡すと、ビューアは manifest を取れず 15 秒後に「読み込んでいません」になる）。
    private func servesPagesByReference(_ book: BookRow, userExtensions: UserExtensionMap) async -> Bool {
        guard let path = book.path,
              BookCategory.userCategory(path: path, userExtensions: userExtensions) != nil else { return true }
        return await canServePages(path, userExtensions)
    }

    /// 施錠の値を読めなかった（窓を閉じた・DB の失敗）ときの印。どの検証済みの値とも一致しないので、渡す前の確かめで
    /// 「施錠している」になる（`prepareLocalHandoff`）。
    static let unreadableLockCredential = "\u{0}unreadable-lock-credential"

    /// 渡す前に照らす施錠の値。施錠していなければ nil、読めなければ `unreadableLockCredential`。
    ///
    /// ロックの世代は、127.0.0.1 の口が照合に使うのと同じ DB の値（`lock_password_hash`。口は
    /// `ServedLibrary.readLockCredential()`／`lockCredentialOrUnavailable()` で読む）から、発行の直前に読む。メモリ上の
    /// `LibrarySettings.lockPasswordHash` と食い違うと、施錠庫の本が毎回 403 になる。
    /// 窓を閉じた後・DB が閉じているとき・読めなかったときは「施錠していない」に倒さない（倒すと、施錠に結び付かない鍵を
    /// 出し、渡す直前の確かめ直しも通ってしまう）。どの検証済みの値とも一致しない印を返し、「施錠している」として断らせる。
    private func handoffLockCredential() -> String? {
        guard !isClosing, let database else { return Self.unreadableLockCredential }
        do {
            return try database.getLibrarySettingRequiringOpen(key: "lock_password_hash")
        } catch {
            return Self.unreadableLockCredential
        }
    }

    /// 渡す前に見る施錠の状態。`open` は、施錠していないか、この窓が今のパスワードで解錠している。
    enum HandoffLockState { case open, locked, unreadable }

    func handoffLockState() -> HandoffLockState {
        switch handoffLockCredential() {
        case nil: .open
        case Self.unreadableLockCredential?: .unreadable
        case let current?: current == verifiedHash ? .open : .locked
        }
    }

    /// G60: 1 冊を参照ファイルで渡す用意をする（渡すのは `openInExternalViewerSyncing` がまとめて）。開く位置は保存済みの読書位置。
    /// `handoff` はユーザーの選択 1 回の印、`position` はその選択の中の順（「読み込んでいません」のお知らせをまとめるため）。
    private func prepareHandOffToExternalViewer(_ book: BookRow, viewer: ReferenceViewer, handoff: UUID, position: Int,
                                                userExtensions: UserExtensionMap = UserExtensionStore.shared.snapshot)
        async -> Result<ExternalViewerHandoff.PreparedHandoff, ExternalViewerHandoff.Failure> {
        await prepareLocalHandoff(
            book, viewer: viewer, userExtensions: userExtensions,
            onNotUsed: { [weak self] name in
                self?.presentViewerDidNotLoad(book, viewerName: name, handoff: handoff, position: position)
            },
            onUsed: { [weak self] in self?.viewerLoadedBookLater(book.id) },
            // Task 11: 利用者が片付けた本・閉じた窓は確かめ直さない（閉じた後の AppState に触れない）。
            keepsChecking: { [weak self] in
                guard let self, !self.isClosing else { return false }
                return !self.settledViewerDidNotLoadBookIDs(handoff: handoff).contains(book.id)
            })
    }

    /// 1 冊を参照ファイルで渡す用意（いつもの受け渡しと、外部ビューアの頼みによる渡し直しで共用）。
    private func prepareLocalHandoff(_ book: BookRow, viewer: ReferenceViewer, userExtensions: UserExtensionMap,
                                     onNotUsed: @escaping @MainActor @Sendable (_ viewerName: String) -> Void = { _ in },
                                     onUsed: @escaping @MainActor @Sendable () -> Void = {},
                                     keepsChecking: @escaping @MainActor () -> Bool = { true })
        async -> Result<ExternalViewerHandoff.PreparedHandoff, ExternalViewerHandoff.Failure> {
        guard let settings = librarySettings else { return .failure(.tokenUnavailable) }
        let startPage = (try? database?.loadViewerState(bookID: book.id))?.lastPage ?? 0
        return await viewerHandoff.prepareLocal(
            book: book,
            libraryUUID: settings.ensureLibraryUUID(),
            viewer: viewer,
            lockCredential: { [weak self] in
                guard let self else { return Self.unreadableLockCredential }
                return self.handoffLockCredential()
            },
            verifiedLockHash: { [weak self] in self?.verifiedHash },
            startPage: startPage,
            direction: book.pageDirection ?? viewerSettings.pageDirection,
            userExtensions: userExtensions,
            onNotUsed: onNotUsed,
            onUsed: onUsed,
            keepsChecking: keepsChecking)
    }

    // MARK: - 外部ビューアの頼みによる渡し直し（手順は `AppState+ViewerReopen.swift`）

    /// 渡し直す先。今の設定で、この本を参照ファイルで渡す外部ビューア。参照ファイルで渡さない本なら nil。
    func reopenViewer(for book: BookRow, userExtensions: UserExtensionMap) async -> ReferenceViewer? {
        guard let viewer = referenceViewer(for: book),
              await servesPagesByReference(book, userExtensions: userExtensions) else { return nil }
        return viewer
    }

    /// 渡し直す用意。使われたかの確認は始めないので、その知らせは受けない。
    func prepareReopenHandoff(_ book: BookRow, viewer: ReferenceViewer, userExtensions: UserExtensionMap) async
        -> Result<ExternalViewerHandoff.PreparedHandoff, ExternalViewerHandoff.Failure> {
        await prepareLocalHandoff(book, viewer: viewer, userExtensions: userExtensions)
    }

    /// 用意した本を渡し、ビューアの起動の完了まで待つ。
    func deliverReopened(_ item: ExternalViewerHandoff.PreparedHandoff, viewer: ReferenceViewer) async
        -> ExternalViewerHandoff.Failure? {
        await viewerHandoff.deliverReporting(item, viewer: viewer)
    }

    /// G60 v3: 出している「読み込んでいません」のお知らせ: ボタンの id（`watchNotice` は監視フォルダなどと共用なので、
    /// 後の確認で消すときはこの id と一致するお知らせだけを消す）と、どの受け渡しの、どの本のお知らせか（選んだ順の位置つき）。
    /// 本ごとに、知らせてきたビューアの名前を持つ（1 回の選択が種類ごとのビューアで別々のビューアへ渡りうる。最終レビュー B）。
    /// 名前は文言に使い、後から読まれた本を外して出し直すときにも残りの本の名前で書く（Task 11）。
    @ObservationIgnored private(set) var viewerDidNotLoad: (noticeID: UUID, handoff: UUID,
                                                           books: [(position: Int, viewerName: String, book: BookRow)])?
    /// 利用者が片付けた本（お知らせのボタンで従来の開き方で開いた・お知らせを閉じた）と、その選択の印。同じ選択の後の確認
    /// （用意に時間がかかって後から渡った本の確認は後になる）は、これらをお知らせに載せ直さない（ボタンが同じ本をもう一度開かない）。
    @ObservationIgnored private var viewerDidNotLoadSettled: (handoff: UUID, bookIDs: Set<Int>)?

    /// G60 v3: 外部ビューアが参照ファイルの本を読み込まなかった（spec §5.7）。お知らせに従来の開き方
    /// （ファイルのまま外部ビューア）のボタンを付ける。トークンは取り消さない。
    ///
    /// 複数の本を選んで開いたとき、確認は本ごとに 15 秒後に走る（その後の確かめ直しは、読まれたと分かったときだけ
    /// `viewerLoadedBookLater` を呼び、ここは呼ばない）。同じ受け渡しで読まれなかった本は
    /// 1 つのお知らせにまとめ（「n 冊の本を読み込んでいません」）、ボタンはそれらを全部従来の開き方で開く。以前は
    /// 後の本のお知らせが前の本のものを置き換え、ボタンは最後の 1 冊しか開かなかった。
    /// ボタンが開く順は選んだ順（確認の終わる順ではない）。
    /// 窓を閉じた後は何もしない（閉じた窓にお知らせを出さない・最終レビュー E）。
    private func presentViewerDidNotLoad(_ book: BookRow, viewerName: String, handoff: UUID, position: Int) {
        guard !isClosing else { return }
        let settled = settledViewerDidNotLoadBookIDs(handoff: handoff)
        if settled.contains(book.id) { return }
        var entries = viewerDidNotLoad?.handoff == handoff ? viewerDidNotLoad?.books ?? [] : []
        // 片付けた本は載せ直さない（記録は、後の選択で読まれたら消す判断のために残している）。
        entries.removeAll { settled.contains($0.book.id) }
        if !entries.contains(where: { $0.book.id == book.id }) { entries.append((position, viewerName, book)) }
        showViewerDidNotLoad(entries, handoff: handoff)
    }

    /// 「読み込んでいません」のお知らせを、載せる本（選んだ順に並べ直す）で出す（出し直す）。載せる本がどれも同じビューアの
    /// ものならその名前で書き、ビューアが混ざっていれば名指さない文言にする（最後に知らせたビューアの名前にしない）。
    private func showViewerDidNotLoad(_ entries: [(position: Int, viewerName: String, book: BookRow)], handoff: UUID) {
        let entries = entries.sorted { $0.position < $1.position }
        let books = entries.map(\.book)
        let action = NoticeAction(title: String(localized: "従来の開き方で開く")) { [weak self] in
            guard let self else { return }
            self.settleViewerDidNotLoad(handoff: handoff, bookIDs: books.map(\.id))
            for book in books {
                if let err = HelperLauncher.open(book: book, settings: self.viewerSettings) {
                    self.error = err
                    break
                }
            }
        }
        viewerDidNotLoad = (action.id, handoff, entries)
        let names = Set(entries.map(\.viewerName))
        let text: String
        if names.count == 1, let viewerName = names.first {
            text = books.count == 1
                ? String(localized: "\(viewerName) が本を読み込んでいません")
                : String(localized: "\(viewerName) が \(books.count) 冊の本を読み込んでいません")
        } else {
            text = String(localized: "外部ビューアが \(books.count) 冊の本を読み込んでいません")
        }
        watchNotice.present(Notice(kind: .warning, text: text, action: action))
    }

    /// その選択で利用者が片付けた本（ほかの選択の記録なら空）。
    private func settledViewerDidNotLoadBookIDs(handoff: UUID) -> Set<Int> {
        viewerDidNotLoadSettled?.handoff == handoff ? viewerDidNotLoadSettled?.bookIDs ?? [] : []
    }

    /// 「読み込んでいません」のお知らせの本を片付けた（ボタンで開いた・閉じた）。同じ選択の後の確認は、これらを載せ直さない。
    private func settleViewerDidNotLoad(handoff: UUID, bookIDs: [Int]) {
        var ids = viewerDidNotLoadSettled?.handoff == handoff ? viewerDidNotLoadSettled?.bookIDs ?? [] : []
        ids.formUnion(bookIDs)
        viewerDidNotLoadSettled = (handoff, ids)
    }

    /// 書庫の窓のお知らせを手で閉じる（バナーの × と、ボタンを押した後）。「読み込んでいません」のお知らせなら、
    /// 載っていた本を片付けたことにする（同じ選択の後の確認で載せ直さない）。
    func closeWatchNotice() {
        if let shown = viewerDidNotLoad, watchNotice.notice?.action?.id == shown.noticeID {
            settleViewerDidNotLoad(handoff: shown.handoff, bookIDs: shown.books.map(\.book.id))
        }
        watchNotice.dismiss()
    }

    /// G60 v3: 確認（最初の確認・確かめ直し）でビューアが本のトークンを使ったと分かった。出ている「読み込んでいません」に
    /// その本が載っていれば外す（Task 11・2026-12-03 作者の判断: 読み込まれたと確かめられた本はお知らせから消す）。
    /// 残りがあれば冊数を直して出し直し（ボタンは残りの本だけを選んだ順に開く）、残らなければお知らせを消す。
    /// どの受け渡しのお知らせでも同じ（開き直した本が今度は読まれた、など）。載っていない本が読まれても何もしない: 複数の本を
    /// 選んで開いたとき、ほかの本が読まれたことは、読まれなかった本があることを打ち消さない。同じ枠の別のお知らせは消さない。
    /// 片付けた本（ボタン・×）は残りに数えない（載せ直さない）。
    /// 修正 1 回目（レビュー I-1）: 枠がほかのお知らせ（渡せなかった理由・監視フォルダの警告）に取られている間でも、記録からは
    /// 外す（出し直し・消すのは、出ているのがこのお知らせのときだけ）。外さないと、同じ選択の後の確認が古い記録から
    /// 読まれた本を載せ直し、ボタンがそれを開いてしまう（その本の確かめ直しはもう終わっている）。
    private func viewerLoadedBookLater(_ bookID: Int) {
        // 窓を閉じた後は何もしない（最終レビュー E）。
        guard !isClosing else { return }
        guard var shown = viewerDidNotLoad,
              shown.books.contains(where: { $0.book.id == bookID }) else { return }
        guard watchNotice.notice?.action?.id == shown.noticeID else {
            shown.books.removeAll { $0.book.id == bookID }
            viewerDidNotLoad = shown.books.isEmpty ? nil : shown
            return
        }
        let settled = settledViewerDidNotLoadBookIDs(handoff: shown.handoff)
        let remaining = shown.books.filter { $0.book.id != bookID && !settled.contains($0.book.id) }
        if remaining.isEmpty {
            watchNotice.dismiss()
            viewerDidNotLoad = nil
        } else {
            showViewerDidNotLoad(remaining, handoff: shown.handoff)
        }
    }

    func selectAllInCurrentView() {
        selectedBookIDs = Set(displayedBooks.map(\.id))
    }

    /// Refresh selectedBook + displayedSelectedBooks to point at fresh BookRow
    /// values from displayedBooks. Used after bulk metadata mutations so the
    /// detail pane shows current values without requiring re-selection.
    private func refreshSelectedBook() {
        if let oldID = selectedBook?.id,
           let fresh = displayedBooks.first(where: { $0.id == oldID }) {
            selectedBook = fresh
        }
        refreshDisplayedSelectedBooks()
    }

    /// Re-derive displayedSelectedBooks from displayedBooks ∩ selectedBookIDs.
    /// Call after displayedBooks updates so the detail pane sees fresh values.
    private func refreshDisplayedSelectedBooks() {
        displayedSelectedBooks = displayedBooks.filter { selectedBookIDs.contains($0.id) }
    }

    /// 何冊かの最新値を、**画面が読む全ての場所**へ 1 回で反映する（G34b で `handleExternalBookChange`
    /// から切り出した 1 冊版を、G62 で複数冊にした）。
    ///
    /// ★ 反映先が 3 つある点がこの処理の要:
    /// - `displayedBooks` — 各種操作の母集合。**グリッドはこれを描画していない**
    /// - `sortedDisplayedBooks` — **グリッドが `ForEach` で描画する実体**（`LibraryBrowserView`）
    /// - `displayedSelectedBooks` / `selectedBook` — 詳細ペイン
    ///
    /// G62（spec §6.4）: リスト表示（NSTableView 版）へは**行の信号**（`bookListChanges`）で知らせる。構造の版
    /// （`sortedDisplayedBooksVersion`）は上げない —— 上げると表は全体を作り直す（12k 件で 1 件 20 秒かかった原因）。
    /// 値が同じ本（`fresh == old`）は信号を出さない。一覧に居ない本は配列に足さない（spec §6.6・Q4 (a)）。
    /// `displayedSelectedBooks` は、変わった本が選択中のときだけ代入し直す。
    ///
    /// - Parameter allowResort: 並び順に影響する変更のとき、並べ直してよいか。
    ///   `true`（外部変更）: 全部入れた後に 1 回だけ並べ直す。構造の版は上げないので、表は動いた行だけを
    ///   外して入れ直す（spec §6.5・Q3 (a)）。
    ///   `false`（巻送り経路）: 読み進めるたびに背景の一覧でその本が先頭へジャンプするのを
    ///   避けるため、値だけ差し替えて位置は据え置く（ユーザー選択済みの方針）。
    private func applyFreshBooks(_ freshBooks: [BookRow], allowResort: Bool) {
        guard !freshBooks.isEmpty else { return }
        let displayedIndex = Self.rowIndexes(of: Set(freshBooks.map(\.id)), in: displayedBooks)
        let mode = librarySettings?.sortMode ?? .column
        let colSort = librarySettings?.listViewSort ?? ColumnSort(column: .dateAdded, ascending: false)
        var changed: [Int: BookRow] = [:]
        var needsResort = false
        for fresh in freshBooks {
            if selectedBook?.id == fresh.id, selectedBook != fresh { selectedBook = fresh }
            guard let idx = displayedIndex[fresh.id] else { continue }   // 一覧に居ない本は足さない
            let old = displayedBooks[idx]
            guard old != fresh else { continue }                         // 無変化は信号を出さない
            displayedBooks[idx] = fresh
            changed[fresh.id] = fresh
            if sortOrderAffected(old: old, new: fresh, sortMode: mode, columnSort: colSort) { needsResort = true }
        }
        guard !changed.isEmpty else { return }
        if needsResort && allowResort {
            resortSortedDisplayedBooks()
        } else {
            for (id, sortedIdx) in Self.rowIndexes(of: Set(changed.keys), in: sortedDisplayedBooks) {
                if let fresh = changed[id] { sortedDisplayedBooks[sortedIdx] = fresh }
            }
        }
        bookListChanges.markContent(Set(changed.keys))
        if !selectedBookIDs.isDisjoint(with: changed.keys) { refreshDisplayedSelectedBooks() }
    }

    /// G62: `books` を 1 回だけ走査し、`ids` に入っている本の行番号を返す（本ごとに `firstIndex` を引かない）。
    private static func rowIndexes(of ids: Set<Int>, in books: [BookRow]) -> [Int: Int] {
        var out: [Int: Int] = [:]
        guard !ids.isEmpty else { return out }
        out.reserveCapacity(ids.count)
        for (i, book) in books.enumerated() where ids.contains(book.id) {
            out[book.id] = i
            if out.count == ids.count { break }
        }
        return out
    }

    /// Re-sort displayedBooks into sortedDisplayedBooks. Call after
    /// displayedBooks, listViewSort, or sortMode changes.
    /// G62: 構造の版を上げる（表は全体を作り直す）。外部の変更で並びが動いたときは `resortSortedDisplayedBooks()` だけを使う。
    func refreshSortedDisplayedBooks() {
        resortSortedDisplayedBooks()
        sortedDisplayedBooksVersion &+= 1
        bookListChanges.reset()
        updateHasDisplayedBooks()
    }

    /// G62（spec §6.5）: `displayedBooks` から並べ直すだけ（構造の版は上げない）。どちらの並べ方も `displayedBooks` から
    /// 並べる安定なソートなので、値の変わらなかった本どうしの順は変わらない（表は動いた行だけを外して入れ直せる。
    /// 崩れたら `ListUpdatePlanner` が `.full` に落とす）。
    private func resortSortedDisplayedBooks() {
        let start = ContinuousClock().now
        let n = displayedBooks.count
        Self.sortLogger.info("[sort] start n=\(n)")
        let mode = librarySettings?.sortMode ?? .column
        switch mode {
        case .seriesVolumeAsc:
            sortedDisplayedBooks = displayedBooks.sortedBySeriesAndVolume()
        case .seriesVolumeDesc:
            sortedDisplayedBooks = displayedBooks.sortedBySeriesAndVolume().reversed()
        case .column:
            let sort = librarySettings?.listViewSort ?? ColumnSort(column: .dateAdded, ascending: false)
            sortedDisplayedBooks = displayedBooks.sortedByColumn(sort)
        }
        let elapsed = start.duration(to: .now)
        Self.sortLogger.info("[sort] done n=\(n) elapsed=\(elapsed.description)")
    }

    /// G62: `hasDisplayedBooks` を、値が変わったときだけ代入する。
    private func updateHasDisplayedBooks() {
        let has = !sortedDisplayedBooks.isEmpty
        if hasDisplayedBooks != has { hasDisplayedBooks = has }
    }

    /// Reloads the favorites cache from DB. Call after favorites table mutations.
    func reloadFavoritesCache() {
        guard let db = database, let favID = favoritesShelfID else {
            favoritesBookIDs = []
            return
        }
        do {
            favoritesBookIDs = Set(try db.fetchBooksInPlaylist(playlistID: favID).map { $0.id })
        } catch {
            self.error = .unexpected(error)
        }
    }

    // MARK: - v0.5a — Detail pane editing

    /// Apply patch to a single book via UndoableCommand (Undo supported).
    /// Title empty validation is enforced by Database.updateBook inside the command.
    func applyPatch(bookID: Int, patch: BookPatch, undoManager: UndoManager? = nil) {
        guard let db = database else { return }
        do {
            let cmd = try PatchBooksCommand.prepare(patches: [(bookID: bookID, patch: patch)], database: db)
            try perform(cmd, undoManager: undoManager)
            refreshSelectedBook()
            if let uuid = librarySettings?.libraryUUID {
                ServerController.shared.publishLiveEvent(.bookChanged(library: uuid, bookID: bookID))
            }
        } catch BookPatchError.emptyTitle {
            self.error = .titleRequired
        } catch {
            self.error = .unexpected(error)
        }
    }

    // MARK: - Phase 2.5c Task 15: Undo-aware edit / delete helpers

    /// Apply a patch to one or more books via PatchBooksCommand (Undo supported).
    /// Single-select: bookIDs = [id]. Multi-select: bookIDs = many ids.
    /// Title in patch is silently ignored when bookIDs.count > 1 (safety).
    @discardableResult
    func applyPatch(
        bookIDs: [Int],
        patch: BookPatch,
        undoManager: UndoManager?
    ) throws -> Int {
        guard !bookIDs.isEmpty else { return 0 }
        var p = patch
        if bookIDs.count > 1 { p.title = nil }
        guard !p.isEmpty, let db = database else { return 0 }
        let patches: [(bookID: Int, patch: BookPatch)] = bookIDs.map { ($0, p) }
        let cmd = try PatchBooksCommand.prepare(patches: patches, database: db)
        try perform(cmd, undoManager: undoManager)
        if let uuid = librarySettings?.libraryUUID {
            for id in bookIDs {
                ServerController.shared.publishLiveEvent(.bookChanged(library: uuid, bookID: id))
            }
        }
        return bookIDs.count
    }

    /// Delete books from library (DB-only) via DeleteBooksCommand (Undo supported).
    /// Thumbnail cleanup is handled by callers after this returns.
    @discardableResult
    func deleteBooksFromLibrary(
        bookIDs: [Int],
        undoManager: UndoManager?
    ) throws -> Int {
        guard !bookIDs.isEmpty, let db = database else { return 0 }
        let cmd = try DeleteBooksCommand.prepare(bookIDs: bookIDs, database: db)
        try perform(cmd, undoManager: undoManager)
        if let uuid = librarySettings?.libraryUUID {
            ServerController.shared.publishLiveEvent(.structureChanged(library: uuid))
        }
        return bookIDs.count
    }

    /// スタンプ pane の「値 chip クリック」を Undo 可能に処理する。
    /// 各 book の現在値を読み取り、MultiValueParser.append した結果を BookPatch で適用する。
    /// これにより ⌘Z でスタンプ適用前の状態に戻せる。
    func applyStampValue(
        _ value: String,
        patchKeyPath: WritableKeyPath<BookPatch, String?>,
        bookIDs: [Int],
        database: Database,
        currentValues: [Int: String?],
        undoManager: UndoManager?
    ) throws {
        guard !bookIDs.isEmpty else { return }
        var perBookPatches: [(bookID: Int, patch: BookPatch)] = []
        for id in bookIDs {
            let current: String? = currentValues[id] ?? nil
            let (appended, _) = MultiValueParser.append(to: current, value: value)
            var patch = BookPatch()
            patch[keyPath: patchKeyPath] = appended
            perBookPatches.append((bookID: id, patch: patch))
        }
        guard !perBookPatches.isEmpty else { return }
        let cmd = try PatchBooksCommand.prepare(patches: perBookPatches, database: database)
        try perform(cmd, undoManager: undoManager)
        if let uuid = librarySettings?.libraryUUID {
            for id in bookIDs {
                ServerController.shared.publishLiveEvent(.bookChanged(library: uuid, bookID: id))
            }
        }
    }

    /// スタンプ pane の「消去 chip クリック」を Undo 可能に処理する。
    /// BookPatch で当該フィールドを空文字列に設定 (COALESCE pattern で NULL 相当)。
    func clearStampValue(
        patchKeyPath: WritableKeyPath<BookPatch, String?>,
        bookIDs: [Int],
        undoManager: UndoManager?
    ) throws {
        guard !bookIDs.isEmpty else { return }
        var patch = BookPatch()
        patch[keyPath: patchKeyPath] = ""
        try applyPatch(bookIDs: bookIDs, patch: patch, undoManager: undoManager)
    }

    // MARK: - 4.2c-6a: StampColumnView 汎用化に伴う高レベル スタンプ操作

    /// StampField → BookPatch の対応する String? WritableKeyPath。
    private func stampPatchKeyPath(_ field: StampField) -> WritableKeyPath<BookPatch, String?> {
        switch field {
        case .genre:    return \BookPatch.genre
        case .neta:     return \BookPatch.neta
        case .keywordA: return \BookPatch.keywordA
        case .keywordB: return \BookPatch.keywordB
        case .keywordC: return \BookPatch.keywordC
        }
    }

    /// 選択本へスタンプ値を append 適用（undo スナップショット込み）。
    func applyStamp(field: StampField, value: String) {
        guard let db = database else { return }
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        var currentValues: [Int: String?] = [:]
        for id in ids {
            if let row = displayedBooks.first(where: { $0.id == id }) {
                switch field {
                case .genre:    currentValues[id] = row.genre
                case .neta:     currentValues[id] = row.neta
                case .keywordA: currentValues[id] = row.keywordA
                case .keywordB: currentValues[id] = row.keywordB
                case .keywordC: currentValues[id] = row.keywordC
                }
            }
        }
        do {
            try applyStampValue(value, patchKeyPath: stampPatchKeyPath(field), bookIDs: ids,
                                database: db, currentValues: currentValues, undoManager: nil)
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// 選択本の当該スタンプフィールドを消去。
    func clearStamp(field: StampField) {
        let ids = Array(selectedBookIDs)
        guard !ids.isEmpty else { return }
        do {
            try clearStampValue(patchKeyPath: stampPatchKeyPath(field), bookIDs: ids, undoManager: nil)
        } catch {
            self.error = .unexpected(error)
        }
    }

    /// スタンプ定義（チップ候補値）を追加（重複 skip）。選択があれば併せて適用（既存挙動）。
    func addStampDefinition(field: StampField, value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if let settings = librarySettings {
            var defs = settings.stampDefinitions
            var fieldDefs = defs[field.dbColumn] ?? []
            if !fieldDefs.contains(trimmed) {
                fieldDefs.append(trimmed)
                defs[field.dbColumn] = fieldDefs
                settings.stampDefinitions = defs
                if let uuid = settings.libraryUUID {
                    ServerController.shared.publishLiveEvent(.settingsChanged(library: uuid))
                }
            }
        }
        if !selectedBookIDs.isEmpty { applyStamp(field: field, value: trimmed) }
    }

    /// 4.2c-6a: スタンプ定義を削除する。ショートカット定義のみ除去し、既に本に付与済みの値は変更しない。
    func deleteStampDefinition(field: StampField, value: String) {
        guard let settings = librarySettings else { return }
        var defs = settings.stampDefinitions
        if var fieldDefs = defs[field.dbColumn], let i = fieldDefs.firstIndex(of: value) {
            fieldDefs.remove(at: i)
            defs[field.dbColumn] = fieldDefs
            settings.stampDefinitions = defs
            if let uuid = settings.libraryUUID {
                ServerController.shared.publishLiveEvent(.settingsChanged(library: uuid))
            }
        }
    }

    // MARK: - Phase 2.5c spec a: UndoableCommand integration

    /// Executes an UndoableCommand and registers undo/redo handlers with the given UndoManager.
    /// If undoManager is nil, the command is executed without undo support.
    ///
    /// Forward 経路: caller (例: setCoverImageName) は呼び出し前に file regenerate + cache
    /// purge を await 済なので、ここでは DB を進めて view を refresh するだけで良い。
    /// Undo / Redo 経路は NSUndoManager の closure 内から `undoPerformAsync` / `redoPerformAsync`
    /// を Task wrap で起動する。これにより DB 更新前に file regenerate + cache purge を await
    /// できるので、view re-render 時に cache miss が保証され、Detail Pane / grid とも 1 回の
    /// re-render で正しい thumbnail が表示される (SwiftUI view tree への追加 trigger 不要)。
    func perform(_ command: UndoableCommand, undoManager: UndoManager?) throws {
        guard let db = database else { return }
        try command.perform(database: db)
        try refreshDisplayedBooks()
        refreshSelectedBook()
        // 引数の undoManager (= SwiftUI @Environment 由来) は無視。常に AppState 所有の
        // self.undoManager に register する。Edit menu の ⌘Z はこの instance に bind 済。
        // 互換のため引数自体は残す (caller を一括変更しないで済むように)。
        registerUndoableHandler(for: command)
        undoStateVersion += 1  // SwiftUI に stack state 変化を通知
        _ = undoManager  // 引数受け取りつつ未使用 (互換シグネチャ維持)
    }

    /// NSUndoManager の `isUndoing` / `isRedoing` flag は closure 実行中だけ true で、
    /// その間に同 undoManager に対して `registerUndo` を呼ぶと「逆方向 (redo / undo) 用 handler」
    /// として正しく stack に積まれる。Task wrap で flag が消えてから register すると
    /// 「新規 forward 操作」として undo stack に push されてしまい、結果として ⌘Z が
    /// 「undo → 新規 undo (実は redo) → undo …」を繰り返す cycle に陥る (2026-05-24 観測)。
    ///
    /// 構造的対策: registerUndo の closure 内で **sync に同じ helper を再帰 register**
    /// (= flag が true な間に register が完了する)。actual な DB undo/redo + file regenerate
    /// は別 Task で async に流す。direction は closure 内 sync で capture して Task に渡す。
    private func registerUndoableHandler(for command: UndoableCommand) {
        let um = self.undoManager
        um.registerUndo(withTarget: self) { [weak self] _ in
            guard let self else { return }
            // direction を sync capture (Task 実行時には flag は既に消えている)
            let direction: UndoDirection = um.isUndoing ? .undo : (um.isRedoing ? .redo : .undo)
            Self.coverLogger.info("registerUndoable closure FIRED, direction=\(direction.rawValue, privacy: .public), action=\(command.actionName, privacy: .public)")
            // 逆方向の handler を sync re-register。NSUndoManager の flag を尊重した stack 操作。
            self.registerUndoableHandler(for: command)
            // actual work を Task で async (DB I/O + file regenerate を await できる)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    switch direction {
                    case .undo:
                        try await self.applyUndoSide(command)
                    case .redo:
                        try await self.applyRedoSide(command)
                    }
                    self.undoStateVersion += 1
                } catch {
                    Self.coverLogger.error("apply\(direction.rawValue, privacy: .public)Side threw \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        um.setActionName(command.actionName)
    }

    private enum UndoDirection: String { case undo, redo }

    /// Undo path: cover 変更を含む PatchBooksCommand なら、DB undo の **前** に
    /// 元の cover に対応する file regenerate + cache purge を await する。
    /// その後 DB undo → refresh で view re-render → BookCell / CoverImageView の
    /// `.task(id:)` が cache miss (purge 済) → disk から元 file 読込 → 元 image 表示。
    /// register は呼び出し元 (registerUndoableHandler) が closure 内 sync で実施済。
    private func applyUndoSide(_ command: UndoableCommand) async throws {
        guard let db = database else { return }

        if let patchCmd = command as? PatchBooksCommand {
            await prepareCoverFiles(forPatches: patchCmd.previousValues.map { ($0.key, $0.value) },
                                    direction: "undo")
        }

        try command.undo(database: db)
        Self.coverLogger.info("applyUndoSide: command.undo done, action=\(command.actionName, privacy: .public)")
        try refreshDisplayedBooks()
        refreshSelectedBook()

        // DeleteBooksCommand の Undo 時: 削除されたサムネイルを再生成する。
        // Thumbnail cleanup は Undo 対象外のため、restoreBook 後にファイルが存在しない。
        if let deleteCmd = command as? DeleteBooksCommand {
            let restoredIDs = Set(deleteCmd.bookIDs)
            let booksToRegenerate = displayedBooks.filter { restoredIDs.contains($0.id) }
            for book in booksToRegenerate {
                Task { await self.regenerateThumbnail(for: book) }
            }
        }
    }

    /// Redo path: cover 変更を含む PatchBooksCommand なら、DB redo の **前** に
    /// forward 後の cover に対応する file regenerate + cache purge を await する。
    /// register は呼び出し元 (registerUndoableHandler) が closure 内 sync で実施済。
    private func applyRedoSide(_ command: UndoableCommand) async throws {
        guard let db = database else { return }

        if let patchCmd = command as? PatchBooksCommand {
            let entries: [(Int, BookPatch)] = patchCmd.patches.map { ($0.bookID, $0.patch) }
            await prepareCoverFiles(forPatches: entries, direction: "redo")
        }

        try command.perform(database: db)
        Self.coverLogger.info("applyRedoSide: command.perform done, action=\(command.actionName, privacy: .public)")
        try refreshDisplayedBooks()
        refreshSelectedBook()
    }

    /// undo / redo の DB 更新前に呼ばれる helper。各 patch が cover を変更するなら、
    /// 該当方向の cover 値で thumbnail.jpg を書き直し、cache を purge する。
    /// patch.coverImageName が nil かつ clearCoverImageName == false なら no-op。
    private func prepareCoverFiles(
        forPatches entries: [(Int, BookPatch)],
        direction: String
    ) async {
        let thumbDir = bundleURL.appending(path: "Thumbnails")
        // G64: 一覧は操作の始めに 1 回だけ読む（本ごとに読み直さない）。
        let userExtensions = self.userExtensions()
        for (id, patch) in entries {
            guard patch.coverImageName != nil || patch.clearCoverImageName else { continue }
            let preferredName: String? = patch.clearCoverImageName ? nil : patch.coverImageName
            if patch.coverImageName == CoverSource.externalSentinel { continue }   // 外部表紙は自前で thumbnail を書く
            guard let book = displayedBooks.first(where: { $0.id == id }),
                  let path = book.path else { continue }
            let sourceURL = URL(fileURLWithPath: path)
            // G50: アーカイブ以外（動画・PDF・EPUB・単独画像）でも書き直す。
            // 以前は extractor を持つ形式だけ書き直していたため、動画で場面を選んだあとに
            // 取り消すと **DB は自動なのに thumbnail は選んだ場面のまま**というずれが残った
            // （purge も同じ continue で飛ばされていた）。
            do {
                let data = try await CoverRefresher.extractCoverData(
                    sourceURL: sourceURL, preferredName: preferredName, userExtensions: userExtensions)
                try CoverRefresher.regenerateFromImageData(
                    bookID: id, imageData: data, thumbnailsDirURL: thumbDir)
                Self.coverLogger.info("prepareCoverFiles: \(direction, privacy: .public) file written, bookID=\(id, privacy: .public)")
            } catch {
                Self.coverLogger.error("prepareCoverFiles: \(direction, privacy: .public) file write failed bookID=\(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            await thumbnailLoader?.purge(bookID: id)
            Self.coverLogger.info("prepareCoverFiles: \(direction, privacy: .public) cache purged, bookID=\(id, privacy: .public)")
        }
    }

    // MARK: - Phase 2.5c spec b Task 8: cover_image_name setter

    /// 単一 book の cover_image_name を設定 (Undo 対応 + 即時反映)。
    /// **重要な順序**: file write → cache purge → DB 更新の順で、
    /// view 再 render trigger 時に disk + cache 共に新 state を保証する。
    /// name == nil → clearCoverImageName: true (自動に戻す)
    /// name != nil → coverImageName: name (手動指定)
    /// 指定した画像を取り出せても画像として読めなければ `CoverRefreshError.noCoverImage` を投げ、
    /// 今の表紙も DB の名前も変えない。
    @MainActor
    func setCoverImageName(
        _ name: String?,
        for bookID: Int,
        undoManager: UndoManager?
    ) async throws {
        guard let book = displayedBooks.first(where: { $0.id == bookID }) else { return }
        guard let path = book.path else { return }

        let umStatus: String = (undoManager == nil) ? "nil" : "set"
        Self.coverLogger.info("setCoverImageName: bookID=\(bookID, privacy: .public), name=\(name ?? "nil", privacy: .public), undoManager=\(umStatus, privacy: .public)")

        // === Step 1: file write を await (DB 更新 / view 再 render の前) ===
        let sourceURL = URL(fileURLWithPath: path)
        // G50: 「自動に戻す」は形式に依らず thumbnail を作り直す。アーカイブ限定にしていたため、
        // 動画で場面を選んだあとに自動へ戻しても、ディスク上は選んだ場面のまま残っていた。
        let thumbDir = bundleURL.appending(path: "Thumbnails")
        // The extraction itself can also throw `.noCoverImage` (a book without a cover); only unreadable data stops here.
        var extracted = false
        do {
            let data = try await CoverRefresher.extractCoverData(sourceURL: sourceURL, preferredName: name)
            extracted = true
            try CoverRefresher.regenerateFromImageData(
                bookID: bookID, imageData: data, thumbnailsDirURL: thumbDir)
            Self.coverLogger.info("setCoverImageName: file written (pre-DB), bookID=\(bookID, privacy: .public)")
        } catch CoverRefreshError.noCoverImage where extracted && name != nil {
            Self.coverLogger.error("setCoverImageName: chosen image is not readable, bookID=\(bookID, privacy: .public)")
            throw CoverRefreshError.noCoverImage
        } catch {
            Self.coverLogger.error("setCoverImageName: file write failed: \(error.localizedDescription)")
            // file write 失敗しても DB 更新は続行 (UI が古い image のままで残る、許容)
        }

        // === Step 2: cache purge (DB 更新の前) ===
        await thumbnailLoader?.purge(bookID: bookID)
        Self.coverLogger.info("setCoverImageName: cache purged (pre-DB), bookID=\(bookID, privacy: .public)")

        // === Step 3: DB 更新 + Undo 登録 (view 再 render trigger) ===
        let patch: BookPatch = (name == nil)
            ? BookPatch(clearCoverImageName: true)
            : BookPatch(coverImageName: name)
        try applyPatch(bookIDs: [bookID], patch: patch, undoManager: undoManager)
        Self.coverLogger.info("setCoverImageName: applyPatch done, bookID=\(bookID, privacy: .public)")
    }

    // MARK: - Phase G4a: 外部画像を表紙に

    /// 外部画像を表紙に設定する（thumbnail.jpg を外部画像へ置換＋coverImageName="@external"＋crop・Undo 対応）。
    /// **重要な順序**: file write → cache purge → DB 更新(Undo) → crop 書込 の順。
    /// prepareCoverFiles は @external を skip するので、initial apply / redo で外部 thumbnail は保持される。
    /// crop は BookPatch に持たないため、既存 crop 経路（updateBookCoverCropRect・JSON or NULL）で別途書く。
    @MainActor
    func setExternalCover(bookID: Int, imageData: Data, cropRect: CGRect?, undoManager: UndoManager?) async throws {
        guard displayedBooks.contains(where: { $0.id == bookID }) else { return }
        let umStatus: String = (undoManager == nil) ? "nil" : "set"
        Self.coverLogger.info("setExternalCover: bookID=\(bookID, privacy: .public), crop=\(cropRect == nil ? "nil" : "set", privacy: .public), undoManager=\(umStatus, privacy: .public)")
        let thumbDir = bundleURL.appending(path: "Thumbnails")
        // Step 1: file write（DB 更新前）
        do {
            try CoverRefresher.regenerateFromImageData(bookID: bookID, imageData: imageData, thumbnailsDirURL: thumbDir)
            Self.coverLogger.info("setExternalCover: thumbnail written (pre-DB), bookID=\(bookID, privacy: .public)")
        } catch {
            Self.coverLogger.error("setExternalCover: thumbnail write failed bookID=\(bookID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw error
        }
        // Step 2: cache purge（DB 更新前）
        await thumbnailLoader?.purge(bookID: bookID)
        // Step 3: DB 更新＋Undo（coverImageName=@external）。prepareCoverFiles は @external を skip。
        let patch = BookPatch(coverImageName: CoverSource.externalSentinel)
        _ = try applyPatch(bookIDs: [bookID], patch: patch, undoManager: undoManager)
        // Step 4: crop 書込（既存 crop 経路。nil=クロップ解除で NULL）。失敗はログ（表紙自体は確定済み）。
        let cropJSON = cropRect.map(BookRow.encodeCoverCropRect)
        do {
            try database?.updateBookCoverCropRect(id: bookID, json: cropJSON)
        } catch {
            Self.coverLogger.error("setExternalCover: crop write failed bookID=\(bookID, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        // G22 #2: 外部表紙 A→B 差し替えは coverImageName（@external）も crop も変えないことがあり、
        // BookCell の .task(id:) 識別子が動かず古い表紙のまま残る（G21 Bug A と同クラス・regenerate 側は
        // 既に bump 済みだが setExternalCover が漏れていた）。per-book token を bump して再描画させる。
        coverVersionByBook[bookID, default: 0] &+= 1
        try? refreshDisplayedBooks()
        Self.coverLogger.info("setExternalCover: applyPatch+crop done, bookID=\(bookID, privacy: .public)")
    }

    /// G54-S4 fixup（レビュー指摘 1）: `setVideoSceneCover` 冒頭の book/path 解決失敗を表す。
    /// 従来は黙って `return`（成功扱い）していたが、呼び出し側（`DetailPaneView` の `onPicked`）が
    /// 「表紙の確定に失敗したらクロップを書かない/消さない」ゲートを効かせるには、ここが必ず
    /// 投げる必要がある（黙って return すると catch を素通りしてクロップ書き込みへ進んでしまう）。
    struct VideoSceneCoverTargetUnavailable: Error, LocalizedError {
        var errorDescription: String? { String(localized: "対象の本が見つからないか、ファイルパスが不明です") }
    }

    /// G50: 動画で選んだ場面を表紙にする。`setExternalCover` と同じ順序（ファイル書き込み →
    /// キャッシュ purge → DB 更新）だが、書き込む `cover_image_name` は時刻センチネル `@t=<秒>` で、
    /// `@external` と違って「表紙を再生成」で同じ場面を作り直せる。
    /// G54-S4: クロップは書かない（このメソッドの責務は場面＝秒数から表紙を作るところまで）。
    /// クロップの設定/解除は呼び出し側（`DetailPaneView`）が既存の `onSetCrop`/`onClearCrop` 経路
    /// （`database.updateBookCoverCropRect` を叩く従来のハンドラ）で行う — アーカイブのページを
    /// 選んだときと同じ経路にするため、ここで database を直に叩く形にはしない。
    func setVideoSceneCover(bookID: Int, seconds: Double, undoManager: UndoManager?) async throws {
        // G54-S4 fixup（レビュー指摘 1）: 黙って return せず投げる（呼び出し側のクロップ書き込みゲートのため）。
        guard let book = displayedBooks.first(where: { $0.id == bookID }), let path = book.path else {
            throw VideoSceneCoverTargetUnavailable()
        }
        let sourceURL = URL(fileURLWithPath: path)
        Self.coverLogger.info("setVideoSceneCover: bookID=\(bookID, privacy: .public), t=\(seconds, privacy: .public)")
        let thumbDir = bundleURL.appending(path: "Thumbnails")
        let imageData = try await VideoFrameExtractor.frameData(
            url: sourceURL, seconds: seconds, maxPixelSize: 1200)
        try CoverRefresher.regenerateFromImageData(
            bookID: bookID, imageData: imageData, thumbnailsDirURL: thumbDir)
        await thumbnailLoader?.purge(bookID: bookID)
        let patch = BookPatch(coverImageName: CoverSource.videoTimeSentinel(forSeconds: seconds))
        _ = try applyPatch(bookIDs: [bookID], patch: patch, undoManager: undoManager)
        // 選び直しでは cover_image_name が変わるので識別子は動くが、同じ場面を選び直したときのために
        // per-book token も上げておく（G22 #2 と同じ理由）。
        coverVersionByBook[bookID, default: 0] &+= 1
        try? refreshDisplayedBooks()
    }

    // MARK: - Phase 2.5c spec b Task 6: Thumbnail 再生成 helper

    /// 指定 book の thumbnail を cover_image_name に基づいて再生成。
    /// thumbnail loader cache を purge して UI に再表示を促す。
    /// エラーは log only — UI へのアラートは出さない (Task 8 で background refresh として利用)。
    func regenerateThumbnail(for book: BookRow, refreshUI: Bool = true) async {
        Self.coverLogger.info("regenerateThumbnail: bookID=\(book.id), coverImageName=\(book.coverImageName ?? "nil")")
        let thumbDir = bundleURL.appending(path: "Thumbnails")
        // 外部表紙（@external）: 既存の外部サムネが**存在するとき**だけ保護スキップ。
        // 不在（delete→Undo でサムネごと消える等・外部バイトは復旧不能）なら自動表紙へフォールバックさせ、
        // 恒久的な空白表紙を防ぐ。フォールバック時は preferredName=nil（先頭ページ）で archive 経路へ。
        var preferredName = book.coverImageName
        let extThumb = thumbDir.appendingPathComponent("\(book.id)/thumbnail.jpg")
        let entry = CoverRegen.classifyEntry(
            wasExternal: CoverSource.isExternal(book.coverImageName),
            externalThumbnailExists: FileManager.default.fileExists(atPath: extThumb.path))
        switch entry {
        case .preserveExternal:
            Self.coverLogger.info("regenerateThumbnail: skip external (thumbnail present) bookID=\(book.id, privacy: .public)")
            return
        case .fallbackToAuto:
            Self.coverLogger.warning("regenerateThumbnail: external thumbnail missing → fallback to auto, bookID=\(book.id, privacy: .public)")
            preferredName = nil
        case .notExternal:
            break
        }
        // Bug B fix (G21 #5 smoke follow-up): crop was authored for the now-gone external
        // image; once we fall back to the auto (first-page) cover, that crop no longer
        // applies and would distort the auto cover if left in place.
        //
        // Codex review #4 (G21 followup): defer the actual clear until AFTER a successful
        // write. If `book.path` is nil (guard below) or extraction/resize/write throws, no
        // auto cover is produced — clearing the crop here would discard the restored rectangle
        // for nothing (and leave the book with neither a valid external image nor its crop).
        // Mirror the server restore handler, which clears only on `.wroteAuto`.
        let didFallbackFromExternal = (entry == .fallbackToAuto)
        guard let path = book.path else { return }
        let sourceURL = URL(fileURLWithPath: path)
        do {
            // G21 followup Important #2: フォルダ/zip 系だけでなく単独 PDF・単独画像も対応する
            // 共通抽出（Sources/AppCore/CoverRefresher.swift）。非対応形式は
            // `CoverRefreshError.unsupportedFormat` として個別に log-only で処理する。抽出・resize
            // は CoverRefresher 側で Task.detached に包まれており、MainActor（この関数自体）を
            // ブロックしない（re-review Important 指摘）。
            let data = try await CoverRefresher.extractCoverData(sourceURL: sourceURL, preferredName: preferredName)
            let bookDir = thumbDir.appendingPathComponent("\(book.id)")
            let thumbURL = bookDir.appendingPathComponent("thumbnail.jpg")
            guard let resized = await CoverRefresher.resizeCoverDataOffMain(data, maxPixelSize: 1200) else {
                throw CoverRefreshError.noCoverImage
            }
            // G21 followup Important #1 と同じクラスの保護: 抽出の await 中に別クライアント
            // （埋め込みリモートサーバ経由）が外部表紙をアップロードしていた場合、書き込み直前に
            // 再確認して上書きを防ぐ（LibraryServerCore.regenerateThumbnail と同じ理由）。
            //
            // re-review Critical fix: 「external かつファイルが既に存在する」ときだけ no-op に
            // する。ファイル存在チェックを外すと、関数冒頭の「外部サムネ不在→自動へフォールバック」
            // 分岐（この do ブロックに入る前段で preferredName=nil にしている当のケース）が、
            // ここで無条件に isExternal だけ見て return してしまい死ぬ（コメントにある
            // 「恒久的な空白表紙を防ぐ」目的が壊れる）。PUT /cover-image・setExternalCover は
            // どちらもファイルを書いてから DB を external にするため、「external かつファイル
            // 現存」だけを弾いてもレース対策としては十分（LibraryServerCore.regenerateThumbnail
            // の同じ注記を参照）。
            if let fresh = try? database?.fetchBook(id: book.id) {
                switch CoverRegen.writeDecision(
                    liveIsExternal: CoverSource.isExternal(fresh.coverImageName),
                    liveThumbnailExists: FileManager.default.fileExists(atPath: thumbURL.path),
                    snapshotPath: book.path, livePath: fresh.path) {
                case .skipExternalRace:
                    Self.coverLogger.info("regenerateThumbnail: became external during extraction, skip write bookID=\(book.id, privacy: .public)")
                    return
                case .skipStaleRelink:
                    // Codex review #2 (G21 followup): relink follow-up work runs in independent,
                    // untracked Tasks; extraction suspends for seconds on large sources. If the book
                    // was relinked to a *different* path while this task was extracting from `path`,
                    // a newer regenerate is authoritative and may already have written the correct
                    // cover for the new source — writing our stale extraction (from the now-superseded
                    // path) would overwrite it. Skip when the live path no longer matches the snapshot
                    // we extracted from. (Detached extraction does not inherit cancellation reliably,
                    // so a final state guard is required even if we also cancelled the prior task.)
                    Self.coverLogger.info("regenerateThumbnail: path changed during extraction (stale relink), skip write bookID=\(book.id, privacy: .public)")
                    return
                case .write:
                    break
                }
            }
            try FileManager.default.createDirectory(at: bookDir, withIntermediateDirectories: true)
            try resized.write(to: thumbURL)
            Self.coverLogger.info("regenerateThumbnail: file written, bookID=\(book.id)")
            // Codex review #4 (G21 followup): the crop authored for the now-gone external image is
            // cleared only here — after the auto cover was actually written — not up-front in the
            // fallback branch. If path was nil or extraction/write failed, we never reach this line
            // and the restored crop is preserved (mirrors the server restore handler's `.wroteAuto`
            // gate). Reached only on the external→auto fallback (didFallbackFromExternal) after a
            // real write.
            //
            // Smoke H3 fix (G21 followup): also drop the @external sentinel — the external image is
            // gone and we just wrote a plain auto (first-page) cover, so the row IS auto now. Left
            // as @external the book got stuck: "表紙を再生成"/relink are disabled by the isExternal
            // guard and "自動に戻す" stays enabled, none matching the auto image actually on disk.
            // Clearing coverImageName to nil makes the row consistent with the cover it now shows.
            if didFallbackFromExternal {
                try? database?.updateBook(id: book.id, patch: BookPatch(clearCoverImageName: true))
                try? database?.updateBookCoverCropRect(id: book.id, json: nil)
            }
            // 🔧 Fix A: per-book purge instead of full-cache purge (cheaper + avoids CGImageSource URL cache).
            await thumbnailLoader?.purge(bookID: book.id)
            Self.coverLogger.info("regenerateThumbnail: cache purged (per-book), bookID=\(book.id)")
            // Bug A fix (G21 #5 smoke follow-up): bump the per-book cover token so the grid cell's
            // `.task(id:)`/`.id(...)` and the detail pane's `coverRenderIdentity`/`coverFetchIdentity`
            // (which key on coverVersionByBook, not on coverImageName/crop alone — those two are
            // often unchanged across a regenerate) actually change identity and re-run the image
            // load. Mirrors the already-correct remote path `handleExternalBookChange` (~:1696).
            // Placed here (after a successful write+purge, before the function returns) so it fires
            // exactly once per real thumbnail rewrite — the early returns above (external cover
            // preserved, became-external-during-extraction race) and the catch blocks below (
            // unsupported format, generic failure) never reach this line, since nothing was written.
            coverVersionByBook[book.id, default: 0] &+= 1
            // Codex review #3 (G21 followup): the per-book `refreshDisplayedBooks()` is what made
            // a 40-book bulk folder remap run 40 full list/DB rebuilds on the MainActor — the exact
            // UI churn `RelinkSheet.remapFolder` believed it had deferred to a single trailing
            // `onApplied()`. In bulk mode the caller passes `refreshUI: false`; the per-book cover
            // token is still bumped above (so identities change), and one `refreshDisplayedBooks()`
            // after the whole loop picks up every bumped identity at once. Single-book callers keep
            // the default `true`.
            if refreshUI { try? refreshDisplayedBooks() }
            Self.coverLogger.info("regenerateThumbnail: refresh done (refreshUI=\(refreshUI)), bookID=\(book.id)")
        } catch CoverRefreshError.unsupportedFormat {
            Self.logger.warning("regenerateThumbnail: unsupported format for book \(book.id) path=\(path)")
        } catch {
            Self.logger.error("regenerateThumbnail failed for book \(book.id): \(error.localizedDescription)")
        }
    }

    /// Review follow-up Important #4: ローカル relink（GUI: 右クリック再指定・テーブルの
    /// コンテキストメニュー・RelinkSheet の単冊/フォルダ一括リマップ）共通の後処理。
    /// サーバ側 relink エンドポイント（G21 #5・LibraryServerCore.swift の `/relink` ハンドラ）と
    /// 同じ理由・同じ挙動: relink はファイルが別物になったということなので、自動表紙は
    /// 作り直し、ページ数も新ファイルの実数に更新する。外部/手動表紙は
    /// `regenerateThumbnail(for:)` 内の既存ガードが温存する。relink 自体は既にコミット済みの
    /// 前提で呼ぶため、ここでの失敗はすべて log-only（relink 自体の成否には影響させない —
    /// サーバ側の `try?` と同じ best-effort 方針）。
    /// Codex review #3 (G21 followup): `refreshUI` は表紙再生成後の `refreshDisplayedBooks()` を
    /// 出すか。フォルダ一括リマップ（数十〜数百冊）では `false` を渡して per-book refresh を抑止し、
    /// 呼び出し側が全件完了後に 1 回だけ refresh する（`RelinkSheet.remapFolder`）。単冊 relink は
    /// 既定 `true`。ページ数更新（DB 書込）は refreshUI に関係なく常に行う。
    func refreshCoverAndPageCount(afterRelinkOf bookID: Int, refreshUI: Bool = true) async {
        guard let db = database, let row = try? db.fetchBook(id: bookID) else { return }
        await regenerateThumbnail(for: row, refreshUI: refreshUI)
        // G26 Codex Important #2: サーバ側 `/relink` と同じ理由で、打ち切り読みから出た
        // ページ数は書かない（`TruncatedReadPolicy.pageCountToWrite` が nil を返す）。
        // relink 先が破損コピーだったとき 40 → 13 に縮めると、そのまま「読了」に化けたうえで
        // ビューアのクランプ書き戻しと合わさって読書位置まで失われる。何も書かなければ
        // 修復後の次回オープンで収束する。
        if let content = try? BookContentFactory.make(for: row),
           let live = try? await content.pageCount,
           let pages = TruncatedReadPolicy.pageCountToWrite(
               livePageCount: live, truncated: await content.damageNote != nil) {
            // Codex re-review #2 follow-on: the cover write in regenerateThumbnail is guarded against
            // a superseded relink, but the page count is computed from the originally-fetched `row`
            // (its captured path). `content.pageCount` can await for seconds on a large PDF, during
            // which the book may be relinked again — writing this stale count would overwrite the
            // newer relink's page count. Re-fetch immediately before the write and skip if the live
            // path no longer matches the source we counted (mirrors regenerateThumbnail's path guard).
            guard let latest = try? db.fetchBook(id: bookID),
                  CoverRegen.shouldWritePageCount(snapshotPath: row.path, livePath: latest.path) else {
                Self.coverLogger.info("refreshCoverAndPageCount: path changed during pageCount (stale relink), skip pages write bookID=\(bookID, privacy: .public)")
                return
            }
            try? db.updateBookPages(id: bookID, newPages: pages)
        }
    }

    // MARK: - Phase 2.5c Task 14: 遡及 parser 適用

    /// 全 books に対し FilenameParser を実行し、series/volume の空欄を埋める。
    /// 1 PatchBooksCommand にまとめて Undo 可能にする。
    /// 戻り値: 更新された book 件数 (0 なら何もしなかった)
    @discardableResult
    func recomputeMetadataFromFilenames(undoManager: UndoManager?) throws -> Int {
        guard let db = database else { return 0 }
        let patches = try MetadataCompletion.missingSeriesVolumePatches(in: db)
        guard !patches.isEmpty else { return 0 }
        let cmd = try PatchBooksCommand.prepare(patches: patches, database: db)
        try perform(cmd, undoManager: undoManager)
        return patches.count
    }

    // MARK: - Phase 4.2d-1: 監視フォルダ自動取込

    /// 監視フォルダウォッチャーを（再）構成する。設定変更時にも呼ぶ。
    func reloadFolderWatcher() {
        guard let db = database, let settings = librarySettings else {
            folderWatcher?.stop()
            folderWatcher = nil
            return
        }
        if folderWatcher == nil {
            folderWatcher = FolderWatcher(database: db, bundleURL: bundleURL, settings: settings) { [weak self] result in
                self?.presentWatchSummary(result)
            }
        }
        folderWatcher?.reload()
    }

    func scanWatchedFoldersNow() {
        scanWatchedFoldersNowCallCountForTesting += 1
        folderWatcher?.scanNow()
    }
    /// G72 B19②: `scanWatchedFoldersNow()` が呼ばれた回数（試験が受け口の届き先を見るための継ぎ目）。
    @ObservationIgnored private(set) var scanWatchedFoldersNowCallCountForTesting = 0

    /// 初回プレビューで「取り込む」を押した既存候補を即時取り込む。
    /// FolderWatcher のサイズ安定化デバウンス（2 スキャン必要）を待たず、ユーザー確定済みの
    /// 完結ファイルを直ちに登録する（クリック→即反映の UX）。
    func importWatchedCandidatesNow(_ urls: [URL], presetID: String?) {
        guard !urls.isEmpty, let db = database, let settings = librarySettings else { return }
        let raw = settings.resolvedFilenameFormatRaw(forPresetID: presetID)
        let format = (try? FilenameFormat(raw: raw)) ?? (try! FilenameFormat(raw: "@title"))
        Task { @MainActor in
            let importer = BookImporter(database: db, bundleURL: bundleURL, format: format)
            let result = await importer.add(
                urls: urls,
                autoClassifyEnabled: ImportDefaults.effectiveAutoClassify(db: db),
                thickThreshold: ImportDefaults.effectiveThickThreshold(db: db),
                preferEPUBTitle: ImportDefaults.effectivePreferEPUBTitle(db: db),
                userExtensions: UserExtensionStore.shared.snapshot)
            presentWatchSummary(result)
        }
    }

    private func presentWatchSummary(_ result: BookImporter.ImportResult) {
        try? refreshDisplayedBooks()
        if !result.addedIDs.isEmpty, let uuid = librarySettings?.libraryUUID {
            ServerController.shared.publishLiveEvent(.structureChanged(library: uuid))
        }
        // 文言と種別の判断は `WatchImportNotice.make` に閉じる（純粋関数なのでテストできる）。
        guard let notice = WatchImportNotice.make(result) else { return }
        // 未読の警告を、後から来た成功報告で消さない（理由は `shouldReplace` のコメント）。
        guard WatchImportNotice.shouldReplace(current: watchNotice.notice, with: notice) else { return }
        watchNotice.present(notice)
    }

    // MARK: - Phase 4.1c / G62: external book change handler

    /// サーバ（CLI・MCP・リモート・Web・外部ビューアの読書位置）から届いた変更をまとめて反映する（G62・spec §6.3）。
    /// `ExternalChangeCoalescer` が書庫ごとに貯めた分を、間隔ごとに 1 回ここへ渡す。
    /// - 構造の変化があれば `refreshDisplayedBooks()` を 1 回（本の変更もこれで読み直される）。
    /// - 無ければ本をまとめて読み（**反映するこの時点で**読む。先に読んでおくと、その間にローカルで書いた新しい値
    ///   ＝`markVolumeAsReadAndReflect` などを古い値で上書きしうる）、`applyFreshBooks` で入れる。並びに影響する本が
    ///   あれば 1 回だけ並べ直し、値が同じ本は行の信号を出さない。読めない本は飛ばす（ほかの本は入れる）。
    /// - 表紙はメモリキャッシュを捨ててから、版を 1 回の代入で上げる。
    /// 閉じ始めた・閉じた書庫では何もしない（その分は捨てる）。
    /// Instruments では signpost の区間 "apply"（`ListUpdateLog`・spec §7.1-3）として見える。区間はどの出口でも 1 回だけ閉じる。
    func applyExternalChanges(bookIDs: Set<Int>, structureChanged: Bool) {
        let signposter = ListUpdateLog.signposter
        let interval = signposter.beginInterval("apply", id: signposter.makeSignpostID())
        guard !isClosing, let db = database else {
            signposter.endInterval("apply", interval)
            return
        }
        let start = ContinuousClock.now
        if structureChanged {
            do {
                try refreshDisplayedBooks()
            } catch {
                // 黙って飲まない（fetchBooks の失敗と同じくログに残す）。一覧は前のまま。次の構造の変化か操作で読み直す。
                Self.logger.error("G62: refreshDisplayedBooks failed: \(error.localizedDescription, privacy: .public)")
            }
        } else if !bookIDs.isEmpty {
            let found: [Int: BookRow]
            do {
                found = try db.fetchBooks(ids: bookIDs)
            } catch {
                Self.logger.error("G62: fetchBooks failed: \(error.localizedDescription, privacy: .public)")
                found = [:]
            }
            if found.count < bookIDs.count {
                Self.logger.info("G62: skipped \(bookIDs.count - found.count) changed books that could not be read")
            }
            applyFreshBooks(Array(found.values), allowResort: true)
        }
        if !bookIDs.isEmpty { purgeCoversAndBumpVersions(bookIDs) }
        signposter.endInterval("apply", interval)
        ListUpdateLog.logger.info("apply books=\(bookIDs.count) structure=\(structureChanged) ms=\(ListUpdateLog.ms(start.duration(to: .now)), format: .fixed(precision: 1))")
    }

    /// まとめずに 1 冊だけ反映する入口（Phase 4.1c）。G62: サーバのクロージャはこれを呼ばず
    /// `ExternalChangeCoalescer` を通す。中身は `applyExternalChanges` と同じ。
    func handleExternalBookChange(bookID: Int) {
        applyExternalChanges(bookIDs: [bookID], structureChanged: false)
    }

    /// G4c / G62: リモート由来の変更で表紙が差し替わっている可能性があるため、変わった本のサムネイルの
    /// メモリキャッシュを捨ててから `coverVersionByBook` を**1 回の代入**で上げる（1 冊ずつ上げると、
    /// そのたびに表紙の版を読む View が全部評価し直される）。onBookChanged は変更の種類を持たないので一律に行う。
    /// purge の後に上げるので、再取得は新しい thumbnail を読む。purge はまとめた本全部を 1 回の actor 呼び出しで行う。
    private func purgeCoversAndBumpVersions(_ ids: Set<Int>) {
        let loader = thumbnailLoader
        Task { @MainActor [weak self] in
            await loader?.purge(bookIDs: ids)
            guard let self else { return }
            var next = self.coverVersionByBook
            for id in ids { next[id, default: 0] &+= 1 }
            self.coverVersionByBook = next
        }
    }
}

// MARK: - Phase 2.5c spec b Task 10: chip jump helper

extension AppState {
    /// Detail Pane chip の右矢印クリック時のジャンプ処理。
    /// BrowseField に対応する DetailField なら Browser pane filter で当該フィールドの
    /// selected set を {value} に上書き（他フィールドの filter は維持）。
    /// 対応しない DetailField (title / volume / memo) なら searchQuery に value をセット。
    @MainActor
    func jumpToFilterOrSearch(field: DetailField, value: String) {
        if let browseField = BrowserPaneState.BrowseField(from: field) {
            // FilterState は struct (値型) なので一度コピーして mutate → 書き戻す
            var fs = librarySettings?.filterState ?? FilterState()
            fs.replaceSelection(for: browseField.rawValue, with: [value])
            librarySettings?.filterState = fs
            try? refreshDisplayedBooks()
        } else {
            // 検索欄 fallback (searchQuery の didSet が refreshDisplayedBooks を呼ぶ)
            searchQuery = Self.searchText(forJumpTo: field, value: value)
        }
    }

    /// G76（spec §4.7）: 詳細ペインの値を検索欄へ入れるときの文字列。値が `/` か `<英字>:/` で始まる（正規表現の
    /// 書き方に読まれる）なら、その値に当たるようエスケープした `title:/^…$/`・`memo:/…/`（ほかの欄は列名なしの `/…/`）に直す。
    /// エスケープ後のパターンが 1 項の上限（`RegexSearchQuery.maxPatternLength`）を超えるときは、収まる長さまで
    /// 値の先頭を切って `^` 付きの前方一致にする。それ以外の値は今のまま。
    static func searchText(forJumpTo field: DetailField, value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RegexSearchQuery.looksLikeRegex(trimmed) else { return value }
        // title は値の全体、memo は値のどこか。それ以外（volume など、正規表現の列名が無い欄）は列名なしの
        // `/…/` にして、memo と同じく値のどこかに当てる（エスケープしないと正規表現のエラーになる）。
        let prefix: String
        let anchorWhole: Bool
        switch field {
        case .title: prefix = "title:"; anchorWhole = true
        case .memo: prefix = "memo:"; anchorWhole = false
        default: prefix = ""; anchorWhole = false
        }
        let chars = Array(value.precomposedStringWithCanonicalMapping)
        // `escapedPattern(for:)` は `/` も `\/` にするので、そのまま `/…/` の中に置ける。
        func term(_ count: Int, whole: Bool) -> String {
            let escaped = NSRegularExpression.escapedPattern(for: String(chars.prefix(count)))
            if whole { return anchorWhole ? "\(prefix)/^\(escaped)$/" : "\(prefix)/\(escaped)/" }
            return "\(prefix)/^\(escaped)/"
        }
        func fits(_ text: String) -> Bool {
            do { _ = try RegexSearchQuery.parse(text); return true } catch { return false }
        }
        let whole = term(chars.count, whole: true)
        if fits(whole) { return whole }
        // The longest prefix whose escaped pattern still fits (fitting shrinks monotonically with the prefix).
        var low = 0, high = chars.count
        while low < high {
            let mid = (low + high + 1) / 2
            if fits(term(mid, whole: false)) { low = mid } else { high = mid - 1 }
        }
        return low > 0 ? term(low, whole: false) : value
    }
}

// MARK: - G62: ブラウザ区画（ローカル）の問い合わせを MainActor の外で走らせる

/// G62（spec §6.7）: ブラウザ区画の 1 列の問い合わせに渡す値（MainActor 上で取り出してから外へ渡す）。
/// `AppState`（@MainActor）の中に入れ子にすると隔離を受け継ぐので、ファイルの直下に置く。
struct LocalFacetQueryInput: Sendable {
    let columnSQL: String
    let query: String
    let scope: SidebarScope
    let filter: FilterState
    let upperConstraints: [(String, String)]
}

extension AppState {
    /// G62（spec §6.7）: ブラウザ区画（ローカル）の 1 列の値。入力を MainActor 上で値として取り出し、
    /// `facetQuery`（本番は `db.distinctValues`）は `Task.detached(priority: .userInitiated)` で MainActor の外で走らせる
    /// （`Database` は `@unchecked Sendable`・GRDB の `DatabaseQueue` が直列化する）。
    /// 呼び出した Task が待っている間に取り消されたら、結果もエラーの表示も捨てる（`error` を出さない）。
    /// 呼び出した時点で既に取り消されていたら、問い合わせ自体を走らせない（`Task.detached` には取り消しが伝わらない）。
    func localFacetValues(columnSQL: String, upperConstraints: [(String, String)]) async -> [String] {
        guard let db = database, let item = selectedSidebarItem, let settings = librarySettings else { return [] }
        let scope: SidebarScope
        switch item {
        case .library: scope = .library
        case .favorites:
            guard let f = favoritesShelfID else { return [] }
            scope = .favorites(playlistID: f)
        case .recent: scope = .recent(days: settings.recentDays)
        case .shelf(let id, _, _): scope = .shelf(playlistID: id)
        case .smartShelf(let id, _): scope = .smartShelf(playlistID: id)
        }
        let input = LocalFacetQueryInput(columnSQL: columnSQL, query: acceptedSearchQuery, scope: scope,
                                    filter: settings.filterState, upperConstraints: upperConstraints)
        let run = facetQuery
        if Task.isCancelled { return [] }
        let result = await Task.detached(priority: .userInitiated) { () -> Result<[String], any Error> in
            Result { try run(db, input) }
        }.value
        if Task.isCancelled { return [] }
        switch result {
        case .success(let values):
            return values
        case .failure(let failure):
            // G76（spec §4.9）: 正規表現のエラーは Browser pane を空にするだけ（文は一覧の側が出す。二重に出さない）。
            if failure is SearchQueryError { return [] }
            self.error = .unexpected(failure)
            return []
        }
    }
}
