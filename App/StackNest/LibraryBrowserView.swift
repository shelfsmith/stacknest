// SPDX-License-Identifier: MIT
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LibraryStore
import AppCore

// Identifiable wrapper so [BookRow] can be used with sheet(item:).
struct BookRenameSelection: Identifiable {
    let id = UUID()
    let books: [BookRow]
}

struct LibraryBrowserView: View {
    @Bindable var appState: AppState
    @State private var anchorBookID: Int?  // for shift-click range select
    @State private var currentModifiers: NSEvent.ModifierFlags = []
    @State private var modifierMonitor: Any?
    @State private var showLibrarySettings = false
    @State private var showDuplicateScan = false
    @State private var showRelink = false
    @State private var renameSelection: BookRenameSelection?
    /// Task 5: 自 window への参照。openLibrarySettings 通知受信時に key window 判定に使用。
    @State private var hostWindow: NSWindow?
    @State private var gridViewportWidth: CGFloat = 0   // Phase 2.5k T3rev2: window resize 後の列数再計算用
    @State private var gridViewportHeight: CGFloat = 0  // Phase 2.5k T3rev3: PageUp/Down 用
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        baseModifiersA
            // Phase 2.8: リンク切れ検出シート。openDuplicateScan と同 pattern で key window のみ反応。
            .sheet(isPresented: $showRelink) {
                relinkSheetContent
            }
            .onReceive(NotificationCenter.default.publisher(for: .detectBrokenLinks)) { _ in
                guard hostWindow == nil || NSApp.keyWindow === hostWindow else { return }
                showRelink = true
            }
            .overlay(alignment: .top) {
                VStack(spacing: 6) {
                    // G76（spec §4.7）: 検索の書き間違い・時間切れ。一覧は空にせず、直したら消える（閉じるボタンは無い）。
                    if let message = appState.searchError {
                        SearchErrorRow(message: message)
                            .transition(.opacity)
                    }
                    // G41: 2 つのお知らせは同じ型・同じ表示・同じ寿命の規則で出る。
                    // **どちらも × で閉じられる**（監視フォルダ側には無かった）。
                    if let notice = appState.watchNotice.notice {
                        NoticeBanner(notice: notice) { appState.closeWatchNotice() }
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    // Phase G39: Finder タグ同期の結果。**黙って同期されないのが最悪**なので、
                    // 索引無効・スキップしたタグ・諦めた本は必ずここに出る（警告は自動で消えない）。
                    if let notice = appState.finderTagNotice.notice {
                        NoticeBanner(notice: notice) { appState.finderTagNotice.dismiss() }
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .padding(.top, 10)
                // G76: 検索のエラーの行の出入りだけを動かす（一覧の入れ替わりは動かさない）。
                .animation(.easeInOut, value: appState.searchError)
            }
            .animation(.easeInOut, value: appState.watchNotice.notice)
            .animation(.easeInOut, value: appState.finderTagNotice.notice)
    }

    /// body の modifier chain を A/B に分割して Swift type-checker のタイムアウトを回避する。
    /// Phase 2.8 追加分 (.sheet/$showRelink + .onReceive/.detectBrokenLinks) は body 層に残す。
    private var baseModifiersA: some View {
        baseModifiersB
            .onReceive(NotificationCenter.default.publisher(for: .renameSelectedBooks)) { _ in
                showRenameSheet()
            }
            .sheet(item: $renameSelection) { sel in
                if let db = appState.database, let settings = appState.librarySettings {
                    BookFileRenameSheet(
                        books: sel.books,
                        presets: settings.filenameFormatPresets,
                        initialPresetID: settings.defaultFilenameFormatPresetID,
                        database: db,
                        onComplete: { _ in
                            do { try appState.refreshDisplayedBooks() }
                            catch { appState.error = .unexpected(error) }
                        },
                        bookTypeLabelOverrides: settings.bookTypeLabelOverrides,
                        volumeWidths: (try? db.maxVolumeBySeries(
                            sel.books.compactMap { $0.series }.filter { !$0.isEmpty }))
                            .map { VolumeWidth.widths(fromMaxVolumes: $0) } ?? [:]
                    )
                }
            }
            .onDrop(of: [.fileURL], delegate: BookDropDelegate {
                let targetShelfID = appState.removableShelfID
                return { urls in handleAdd(urls: urls, targetShelfID: targetShelfID) }
            })
            .onReceive(NotificationCenter.default.publisher(for: .moveSelectedBooks)) { _ in
                moveSelectedBooks()
            }
            // M2-2-v3: body レベルで selectAll を受信することで、list/grid 両 view で全選択が動く。
            // grid view 内の gridContent.onReceive は grid 表示時のみ生きているため、
            // body レベルでも受信する必要がある。
            // Fix 5: 複数 library window が開いている場合、frontmost (key) window のみが反応する。
            // Phase 2.5b-ext-v4 の openLibrarySettings と同 pattern。
            .onReceive(NotificationCenter.default.publisher(for: .stacknestSelectAllRequest)) { _ in
                guard hostWindow == nil || NSApp.keyWindow === hostWindow else { return }
                appState.selectAllInCurrentView()
            }
            // Task 6: context menu の keyboardShortcut 表記削除対応。main menu からの削除/ゴミ箱通知を受信。
            // Task 15: DeleteBooksCommand 経由 (Undo 対応)。
            // FX7: scope-aware な 3 択ダイアログを経由する（Delete キーと同一パス）。
            .onReceive(NotificationCenter.default.publisher(for: .stacknestDeleteFromLibraryRequest)) { _ in
                // Fix: 複数 library window が開いていると全窓が反応し確認ダイアログが多重表示される。
                // selectAll と同じく frontmost(key) window のみ反応させる（通知は object:nil で全窓へ届く）。
                guard hostWindow == nil || NSApp.keyWindow === hostWindow else { return }
                guard !appState.selectedBookIDs.isEmpty, let db = appState.database else { return }
                BookDeleteCommand.runScopeAwareDelete(
                    mode: .library,
                    appState: appState,
                    database: db,
                    bundleURL: appState.bundleURL,
                    undoManager: undoManager
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .stacknestMoveToTrashRequest)) { _ in
                guard hostWindow == nil || NSApp.keyWindow === hostWindow else { return }
                guard !appState.selectedBookIDs.isEmpty, let db = appState.database else { return }
                BookDeleteCommand.runScopeAwareDelete(
                    mode: .trash,
                    appState: appState,
                    database: db,
                    bundleURL: appState.bundleURL,
                    undoManager: undoManager
                )
            }
    }

    private var baseModifiersB: some View {
        mainContent
            .background(
                WindowAccessor { window in
                    // Task 5: capture hosting window for key-window-based filtering
                    if self.hostWindow == nil {
                        self.hostWindow = window
                    }
                }
            )
            .onChange(of: appState.selectedSidebarItem) { _, _ in
                anchorBookID = nil
            }
            .onChange(of: appState.librarySettings?.filterState) { _, _ in
                do { try appState.refreshDisplayedBooks() }
                catch { appState.error = .unexpected(error) }
            }
            .onChange(of: appState.librarySettings?.browserPaneState) { _, _ in
                do { try appState.refreshDisplayedBooks() }
                catch { appState.error = .unexpected(error) }
            }
            .alert("Error", isPresented: errorBinding, presenting: appState.error) { _ in
                Button("OK", role: .cancel) { appState.error = nil }
            } message: { e in
                Text(e.errorDescription ?? "Unknown error")
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: showAddPanel) {
                        Label("追加", systemImage: "plus")
                    }
                    .help("ファイルまたはフォルダを追加")
                }
                // 4.2c-8 B1(v2): ライブラリ設定（ラベル等）を歯車から開く（リモートと統一）。
                ToolbarItem(placement: .primaryAction) {
                    Button { showLibrarySettings = true } label: {
                        Label("ライブラリ設定", systemImage: "gearshape")
                    }
                    .help("このライブラリの設定")
                    .disabled(appState.librarySettings == nil)
                }
                // G10: 詳細ペインの表紙表示を per-browser でトグル（このウィンドウのみ・既定 ON）。
                ToolbarItem(placement: .primaryAction) {
                    Button { appState.showDetailCover.toggle() } label: {
                        Label("詳細ペインの表紙", systemImage: appState.showDetailCover ? "photo.fill" : "photo")
                    }
                    .help("詳細ペインの表紙表示を切り替え")
                }
                // G39: Finder タグの手動再照合。**同期を有効にしている庫でだけ出す** ——
                // 既定は「同期しない」で、その庫では押しても意味がないボタンになる
                // （2026-08-24・実機 smoke の要望）。設定シートの「今すぐ再照合」と同じ 1 本を呼ぶ。
                if appState.finderTagSyncField != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button { appState.startFinderTagSync(trigger: .manual) } label: {
                            Label("Finder タグを再照合", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .help("Finder タグと「\(appState.finderTagSyncFieldLabel)」を照合し直す")
                        .disabled(!appState.canStartFinderTagSync)
                    }
                }
            }
            .onAppear { startModifierMonitor() }
            .onDisappear { stopModifierMonitor() }
            .sheet(isPresented: $showLibrarySettings) {
                if let settings = appState.librarySettings {
                    LibrarySettingsSheet(
                        settings: settings,
                        bundleName: appState.bundleURL.deletingPathExtension().lastPathComponent,
                        bundleURL: appState.bundleURL,
                        appState: appState
                    )
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openLibrarySettings)) { _ in
                // Task 5: 複数 library window が開いている場合、key window のみが反応する。
                // hostWindow が nil の場合は fallback として従来動作 (先頭が開く)。
                guard hostWindow == nil || NSApp.keyWindow === hostWindow else { return }
                showLibrarySettings = true
            }
            // Phase 2.7: 重複検出シート。openLibrarySettings と同 pattern で key window のみ反応。
            .sheet(isPresented: $showDuplicateScan) {
                if let settings = appState.librarySettings, let db = appState.database {
                    DuplicateResolutionSheet(
                        settings: settings,
                        database: db,
                        bundleURL: appState.bundleURL,
                        appState: appState
                    )
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openDuplicateScan)) { _ in
                guard hostWindow == nil || NSApp.keyWindow === hostWindow else { return }
                showDuplicateScan = true
            }
    }

    @ViewBuilder
    private var mainContent: some View {
        VStack(spacing: 0) {
            if let settings = appState.librarySettings {
                switch settings.topPaneMode {
                case "stamp":
                    StampPaneView(appState: appState)
                    Divider()
                case "hidden":
                    EmptyView()
                default:
                    BrowserPaneView(
                        browserPaneState: Bindable(settings).browserPaneState,
                        labelFor: { settings.browseLabel(for: $0) },
                        refreshKey: FacetRefreshKey.local(appState, settings: settings),
                        // G62（spec §6.7）: 問い合わせは MainActor の外で走らせる（`AppState.localFacetValues`）。
                        facetValues: { columnSQL, upperConstraints in
                            await appState.localFacetValues(columnSQL: columnSQL, upperConstraints: upperConstraints)
                        }
                    )
                    Divider()
                }
            }
            // Grid view 表示時のみ sub-toolbar を挿入
            if appState.viewMode == .grid, let settings = appState.librarySettings {
                GridSubToolbar(settings: settings)
                Divider()
            }

            Group {
                // G62（spec §6.4）: 配列ではなく Bool を読む（1 冊の変更で、この body 全体を評価し直さない）。
                if !appState.hasDisplayedBooks {
                    emptyStateView
                } else {
                    switch appState.viewMode {
                    case .grid:
                        gridContent
                    case .list:
                        if let settings = appState.librarySettings {
                            BookListView(appState: appState, settings: settings)
                        } else {
                            gridContent  // fallback if settings not yet loaded
                        }
                    }
                }
            }
            // ContentUnavailableView の自然サイズだけだと VStack が中央寄せされて
            // Browser pane の上に大きな空白が出るため、Group を expand させる。
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 空状態の表示（FX2 A8-empty）。
    /// ライブラリ未ロード or ライブラリ自体が空のときだけ「インポート促し」を出し、
    /// ライブラリは読み込まれているが現在のスコープ/フィルタで 0 件のときは中立的な
    /// 「該当する書籍がありません」を出す。
    @ViewBuilder
    private var emptyStateView: some View {
        if appState.database == nil || appState.libraryBookCount == 0 {
            ContentUnavailableView(
                "No library yet",
                systemImage: "books.vertical",
                description: Text("Import a Stackroom XML, or add new books.")
            )
        } else {
            ContentUnavailableView(
                "該当する書籍がありません",
                systemImage: "tray",
                description: Text("このシェルフ・絞り込み条件に一致する書籍はありません。")
            )
        }
    }

    // MARK: - Add panel

    /// 読み込みのパネルで選べる型。Phase 2.5g+h+i fixup v1: 既存 archive 系 + folder + image / pdf / movie / text の
    /// 包括 UTType。G64: 標準の tar（`public.tar-archive`・StackNest が宣言する cbt）と、足した拡張子ごとの型
    /// （どのアプリも宣言していない拡張子は動的な型 `dyn.…` になり、その拡張子のファイルが選べる）を足す。
    ///
    /// 解決できない型は黙って外す（`?? .data` で「全部のファイル」を許さない）。7z の型 ID は
    /// `public.7z-archive` ではなく `org.7-zip.7-zip-archive`。`.image` と `.movie` は avif・jxl・3gp も含むため、
    /// 受け入れの最終判断はパネルの delegate（`AddPanelDelegate`）が `BookDropDelegate.isAcceptable` で行う。
    static func addPanelContentTypes(userExtensions: UserExtensionMap) -> [UTType] {
        let archiveAndFolder: [UTType?] = [
            // archive
            .zip,
            UTType("app.shelfsmith.stacknest.cbz"),
            UTType("app.shelfsmith.stacknest.cbr"),
            UTType("org.7-zip.7-zip-archive"),
            UTType("com.rarlab.rar-archive"),
            UTType("public.tar-archive"),
            UTType("app.shelfsmith.stacknest.cbt") ?? UTType(filenameExtension: "cbt"),
            // folder
            .folder,
            // single files (B18 + B20 + B21)
            .image,           // jpg/png/gif/webp/heic を包含
            .pdf,
            .movie,           // mp4/mov/m4v を包含
            .plainText,
            UTType("org.idpf.epub-container")
        ]
        var types = archiveAndFolder.compactMap { $0 }
        // ドロップが受け付ける拡張子（標準＋足した一覧）を、それぞれの既定の型で並べる。パネルの型の一覧が
        // ドロップの規則と作りとして一致する（cb7・rtf のように上の包括型に入らない標準の拡張子も選べる）。
        types += BookCategory.registrableExtensions(userExtensions: userExtensions).sorted()
            .compactMap { UTType(filenameExtension: $0) }
        return types
    }

    private func showAddPanel() {
        // 拡張子の一覧は開く時に 1 度だけ取り、型・delegate・事後の絞り込みに同じ値を使う。
        let userExtensions = UserExtensionStore.shared.snapshot
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Self.addPanelContentTypes(userExtensions: userExtensions)
        // NSOpenPanel.delegate は weak。runModal() の間ローカル変数で保持する。
        let panelDelegate = AddPanelDelegate(userExtensions: userExtensions)
        panel.delegate = panelDelegate
        let targetShelfID = appState.removableShelfID
        let response = panel.runModal()
        panel.delegate = nil
        if response == .OK {
            // 入力したパスなどが delegate をすり抜けても、ドロップと同じ規則で絞る。
            let urls = panelDelegate.filter(panel.urls)
            guard !urls.isEmpty else { return }
            handleAdd(urls: urls, targetShelfID: targetShelfID)
        }
    }

    /// - Parameter targetShelfID: the shelf shown when the drop was accepted (or the panel opened).
    ///   Callers pin it up front: the URLs load asynchronously and a large import can take a while,
    ///   so the sidebar selection may change before the books arrive (PR #4).
    private func handleAdd(urls: [URL], targetShelfID: Int64?) {
        guard let db = appState.database else { return }
        let targetIsFavorites = targetShelfID != nil && targetShelfID == appState.favoritesShelfID
        Task {
            let format = (try? FilenameFormat(raw: appState.librarySettings?.filenameFormat ?? "@title"))
                ?? (try! FilenameFormat(raw: "@title"))
            let coord = BookAddCoordinator(
                database: db,
                bundleURL: appState.bundleURL,
                format: format
            )
            let result = await coord.add(urls: urls)
            let addedToShelf = appState.addImportedBooks(result, toShelf: targetShelfID)
            do { try appState.refreshDisplayedBooks() }
            catch { appState.error = .unexpected(error) }
            // A drop of only already-registered books still changes shelf membership.
            if !result.addedIDs.isEmpty || addedToShelf, let uuid = appState.librarySettings?.libraryUUID {
                ServerController.shared.publishLiveEvent(.structureChanged(library: uuid))
            }
            if !result.alreadyPresent.isEmpty {
                let alert = NSAlert()
                if addedToShelf {
                    // 英語の語順が変わりうるため、シェルフ／お気に入りは補間せず別キーにする。
                    alert.messageText = targetIsFavorites
                        ? String(localized: "\(result.alreadyPresent.count) 件は登録済みのため、お気に入りへの追加だけ行いました")
                        : String(localized: "\(result.alreadyPresent.count) 件は登録済みのため、シェルフへの追加だけ行いました")
                } else {
                    alert.messageText = String(localized: "\(result.alreadyPresent.count) 件は既に登録済みです")
                }
                alert.runModal()
            }
        }
    }

    // MARK: - Modifier monitor

    private func startModifierMonitor() {
        guard modifierMonitor == nil else { return }
        // 登録時点の modifier state を取得して初期値を確実に空にする。
        // NSEvent.modifierFlags は launchd 経由の起動時に不定値を返す場合がある。
        // flagsChanged が届く前に click が来ても currentModifiers = [] を保証する。
        currentModifiers = []
        modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { event in
            currentModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            return event
        }
    }

    private func stopModifierMonitor() {
        if let monitor = modifierMonitor {
            NSEvent.removeMonitor(monitor)
            modifierMonitor = nil
        }
    }

    @ViewBuilder
    private var gridContent: some View {
        // M1-2-v3: GeometryReader で viewport 高さを取得し、ZStack 最下層に Color.clear を置いて
        // contentShape(Rectangle()) + onTapGesture で全空白領域のタップを受ける。
        // .background() modifier に onTapGesture を付けると hit-testing が無効なため動作しない。
        // Phase 2.5k: ScrollViewReader で proxy を取り出し、矢印 navigation で scrollTo できるようにする。
        GeometryReader { geo in
        ScrollViewReader { scrollProxy in
        ScrollView {
            ZStack(alignment: .topLeading) {
                // 空白タップで選択解除 (最下層)
                Color.clear
                    .contentShape(Rectangle())
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                    .onTapGesture {
                        appState.selectedBookIDs = []
                    }

                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 16) {
                    ForEach(appState.sortedDisplayedBooks, id: \.id) { book in
                        BookCell(book: book, loader: appState.thumbnailLoader, coverVersion: appState.coverVersionByBook[book.id] ?? 0,
                                 favorited: appState.favoritesBookIDs.contains(book.id))
                            .id(book.id)  // Phase 2.5k: scrollProxy.scrollTo(book.id) で参照
                            // FX3 A4: 選択中セルを drag したときは選択全体を運ぶ。
                            // 複数選択は comma-joined 文字列 ("1,2,3")、単体は "5"。
                            // drop 側は受信文字列を "," で split → Int 化して両方を統一処理。
                            .draggable(
                                appState.selectedBookIDs.contains(book.id) && appState.selectedBookIDs.count > 1
                                    ? appState.selectedBookIDs.sorted().map(String.init).joined(separator: ",")
                                    : String(book.id)
                            )
                            .contentShape(Rectangle())
                            // Double-tap (no modifier) → open viewer
                            .onTapGesture(count: 2) {
                                appState.selectedBookIDs = [book.id]
                                appState.selectedBook = book
                                anchorBookID = book.id
                                appState.openBooks([book])
                            }
                            // Single-click: cmd/shift/plain decided by currentModifiers (NSEvent monitor)
                            .onTapGesture {
                                handleGridClick(book: book)
                            }
                            .background(
                                appState.selectedBookIDs.contains(book.id)
                                    ? Color.accentColor.opacity(0.2)
                                    : Color.clear
                            )
                            .contextMenu {
                                bookActionMenuItems(book: book, enabled: true)
                                Divider()
                                sortSubMenu()
                            }
                    }
                }
                .padding()
            }
            .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .topLeading)
        }
        .focusable()
        .focusEffectDisabled()
        .onAppear {
            gridViewportWidth = geo.size.width
            gridViewportHeight = geo.size.height
        }
        .onChange(of: geo.size.width) { _, new in gridViewportWidth = new }
        .onChange(of: geo.size.height) { _, new in gridViewportHeight = new }
        // Phase 2.5k T3rev: focus を持つ view 自身 (= ScrollView に .focusable()) に
        // onKeyPress 群を attach する。bc2740f では .onKeyPress を ScrollView の外側 (=
        // focusable の外側の ScrollViewReader 層) に置いており、SwiftUI の .onKeyPress 仕様
        // (handler view 自身または descendant が focus を持つときのみ発火) を満たさず矢印が
        // 全く発火しなかった (smoke v1 NG)。
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: .down) { press in
            // Caps Lock や .numericPad は無視し、shift/⌘/option/control だけを「修飾子付き」とみなす。
            let active: EventModifiers = [.shift, .command, .option, .control]
            let mods = press.modifiers.intersection(active)
            let books = appState.sortedDisplayedBooks
            guard !books.isEmpty else { return .ignored }

            // press.key → direction を先に解決
            let direction: GridNavigator.Direction
            switch press.key {
            case .upArrow:    direction = .up
            case .downArrow:  direction = .down
            case .leftArrow:  direction = .left
            case .rightArrow: direction = .right
            default: return .ignored
            }

            // ⌘+矢印 の分岐: ⌘+↑ / ⌘+↓ = 先頭/末尾ジャンプ。⌘+← / ⌘+→ = no-op だが key 消費。
            if mods == [.command] {
                switch direction {
                case .up:
                    if let firstIdx = GridNavigator.firstIndex(total: books.count) {
                        selectAndScrollGrid(books: books, targetIndex: firstIdx, scrollProxy: scrollProxy)
                    }
                case .down:
                    if let lastIdx = GridNavigator.lastIndex(total: books.count) {
                        selectAndScrollGrid(books: books, targetIndex: lastIdx, scrollProxy: scrollProxy)
                    }
                case .left, .right:
                    break  // no-op だが下で .handled を返して system 標準動作の暴発を防ぐ
                }
                return .handled
            }

            // option / control 単独 (または shift 以外との組み合わせ) は無視
            guard mods.subtracting([.shift]).isEmpty else { return .ignored }

            // anchor が有効と認める条件: anchorBookID が books に存在 かつ selectedBookIDs に含まれる。
            // empty selection / 残留 anchor は invalid 扱い → 先頭リセット (Finder 準拠)。
            // これにより「何も選択していない状態 + 矢印 → 先頭選択」が安定する。
            let resolvedAnchorIndex: Int? = {
                guard let anchor = anchorBookID,
                      appState.selectedBookIDs.contains(anchor),
                      let idx = books.firstIndex(where: { $0.id == anchor })
                else { return nil }
                return idx
            }()

            guard let anchorIndex = resolvedAnchorIndex else {
                selectAndScrollGrid(books: books, targetIndex: 0, scrollProxy: scrollProxy)
                return .handled
            }

            // shift+矢印 のときは cursor (= 前回 selectedBook) から進める。それ以外は anchor から。
            let startIndex: Int
            if mods.contains(.shift),
               let cursorID = appState.selectedBook?.id,
               let cursorIdx = books.firstIndex(where: { $0.id == cursorID }) {
                startIndex = cursorIdx
            } else {
                startIndex = anchorIndex
            }

            // 列数計算 → newIndex
            // Phase 2.5k T3rev2: geo.size.width の代わりに @State の gridViewportWidth を使用。
            // .onKeyPress closure 内では SwiftUI attribute graph が geo.size.width を再評価しない
            // ため、window resize 後も古い幅が読まれて列数がずれる。gridViewportWidth は
            // onAppear + onChange(of: geo.size.width) 経由で常に最新値に同期済み。
            let itemSize = appState.librarySettings?.gridItemSize ?? 160
            let columns = GridColumnCalculator.columns(
                viewportWidth: gridViewportWidth,
                itemMinSize: itemSize,
                spacing: 16
            )
            guard let newIndex = GridNavigator.nextIndex(
                current: startIndex,
                direction: direction,
                total: books.count,
                columns: columns
            ) else {
                return .handled  // 端で stop、キー消費
            }

            let target = books[newIndex]
            if mods.contains(.shift) {
                // shift+矢印: anchor 固定、anchor〜newIndex を selection に (Finder 同様)
                let lo = min(anchorIndex, newIndex)
                let hi = max(anchorIndex, newIndex)
                appState.selectedBookIDs = Set(books[lo...hi].map(\.id))
                appState.selectedBook = target  // cursor は newIndex の book
                // anchorBookID は変更しない
                scrollProxy.scrollTo(target.id, anchor: .center)
            } else {
                // plain 矢印: 単一選択 + anchor 更新
                selectAndScrollGrid(books: books, targetIndex: newIndex, scrollProxy: scrollProxy)
            }
            return .handled
        }
        // Phase 2.5k T3rev2: grid 側 Enter キーで開く。
        .onKeyPress(keys: [.return], phases: .down) { _ in
            let books = appState.sortedDisplayedBooks
            guard !books.isEmpty else { return .ignored }
            openSelectedBooks()
            return .handled
        }
        // Phase 2.5k T3rev3: テンキー Enter (= NSEvent keyCode 76) は SwiftUI .onKeyPress(.return)
        // では捕捉できないため、Character("\u{0003}") (END OF TEXT) で別途 attach する。
        // macOS は numericPad の Enter キーをこの character として届ける。
        .onKeyPress(KeyEquivalent(Character("\u{0003}")), phases: .down) { _ in
            let books = appState.sortedDisplayedBooks
            guard !books.isEmpty else { return .ignored }
            openSelectedBooks()
            return .handled
        }
        // Phase 2.5k T3rev3: Home/End で先頭/末尾、PageUp/Down で 1 viewport 分の上下移動。
        // grid + list で操作統一感のため。
        .onKeyPress(keys: [.home, .end, .pageUp, .pageDown], phases: .down) { press in
            let books = appState.sortedDisplayedBooks
            guard !books.isEmpty else { return .ignored }

            switch press.key {
            case .home:
                if let idx = GridNavigator.firstIndex(total: books.count) {
                    selectAndScrollGrid(books: books, targetIndex: idx, scrollProxy: scrollProxy)
                }
                return .handled
            case .end:
                if let idx = GridNavigator.lastIndex(total: books.count) {
                    selectAndScrollGrid(books: books, targetIndex: idx, scrollProxy: scrollProxy)
                }
                return .handled
            case .pageUp, .pageDown:
                // 1 ページ分の行数 = viewport.height / (itemSize + spacing)
                let itemSize = appState.librarySettings?.gridItemSize ?? 160
                let rowStride = itemSize + 16
                let rowsPerPage = max(1, Int(gridViewportHeight / rowStride))
                let columns = GridColumnCalculator.columns(
                    viewportWidth: gridViewportWidth,
                    itemMinSize: itemSize,
                    spacing: 16
                )
                let pageDelta = rowsPerPage * columns

                // 現在 index: anchor が valid ならそれ、なければ先頭から
                let resolvedAnchorIndex: Int? = {
                    guard let anchor = anchorBookID,
                          appState.selectedBookIDs.contains(anchor),
                          let idx = books.firstIndex(where: { $0.id == anchor })
                    else { return nil }
                    return idx
                }()
                let currentIndex = resolvedAnchorIndex ?? 0
                let rawIndex = press.key == .pageDown
                    ? currentIndex + pageDelta
                    : currentIndex - pageDelta
                let clampedIndex = max(0, min(books.count - 1, rawIndex))
                selectAndScrollGrid(books: books, targetIndex: clampedIndex, scrollProxy: scrollProxy)
                return .handled
            default:
                return .ignored
            }
        }
        .onKeyPress(keys: [KeyEquivalent("a")], phases: .down) { press in
            guard press.modifiers == .command else { return .ignored }
            appState.selectedBookIDs = Set(appState.sortedDisplayedBooks.map(\.id))
            return .handled
        }
        .onKeyPress(keys: [.delete], phases: .down) { press in
            guard !appState.selectedBookIDs.isEmpty, let db = appState.database else { return .ignored }
            // FX7: scope を見て削除ダイアログを切替。お気に入り/手動シェルフ表示中は 3択
            //   (シェルフから外す / 破壊的削除 / キャンセル)、それ以外は従来 2択。
            //   ⌘⌫ → ゴミ箱モード、⌫ → ライブラリ削除モード。
            BookDeleteCommand.runScopeAwareDelete(
                mode: press.modifiers.contains(.command) ? .trash : .library,
                appState: appState,
                database: db,
                bundleURL: appState.bundleURL,
                undoManager: undoManager
            )
            return .handled
        }
        }  // ScrollViewReader (Phase 2.5k T3rev: focus + key handlers consolidated here)
        .contextMenu {
            // 余白右クリック: 選択中 book があれば Book actions を disabled で表示し
            // 並び替えサブメニューだけ active に。選択 book がない場合は Sort のみ表示。
            if !appState.selectedBookIDs.isEmpty,
               let book = appState.sortedDisplayedBooks.first(where: { appState.selectedBookIDs.contains($0.id) }) {
                bookActionMenuItems(book: book, enabled: false)
                Divider()
            }
            sortSubMenu()
        }
        // M2-2: Grid 表示時は LazyVGrid が NSResponder.selectAll(_:) を提供しないため
        // Edit menu「すべてを選択」が grey out になる。Notification 経由で常時有効な全選択を提供。
        // M2-2-v3: selectAllInCurrentView() でグリッド/リスト両対応の全選択を行う。
        // AppState.selectedBookIDs (@Published) の変更は syncFromAppState() 経由で
        // NSTableView (list view) にも反映される。
        // Fix 5: body レベルの onReceive と同じく、key window のみが反応するようにガード。
        .onReceive(NotificationCenter.default.publisher(for: .stacknestSelectAllRequest)) { _ in
            guard hostWindow == nil || NSApp.keyWindow === hostWindow else { return }
            appState.selectAllInCurrentView()
        }
        } // end GeometryReader
    }

    /// Book アクションメニューの中身。enabled=false で全項目 disabled (Grid 余白右クリック時)。
    @ViewBuilder
    private func bookActionMenuItems(book: BookRow, enabled: Bool) -> some View {
        Button(appState.allSelectedAreFavorites ? "お気に入りから削除" : "お気に入りに追加") {
            ensureSelected(book)
            if appState.allSelectedAreFavorites {
                appState.removeSelectedBooksFromFavorites()
            } else {
                appState.addSelectedBooksToFavorites()
            }
        }
        .disabled(!enabled)
        Divider()
        ratingMenu(forContextBook: book)
            .disabled(!enabled)
        typeMenu(forContextBook: book)
            .disabled(!enabled)
        Button(String(localized: "menu.toggleUnread", defaultValue: "未読チェック")) {
            ensureSelected(book)
            appState.toggleUnreadForSelected()
        }
        .disabled(!enabled)
        // FX3 A6/A8: シェルフへの追加・除外 (cell の enabled menu のみ。
        // 余白の disabled menu には出さない)。
        if enabled {
            if !appState.manualShelves.isEmpty {
                Menu("シェルフに追加") {
                    ForEach(appState.manualShelves, id: \.id) { shelf in
                        Button(shelf.title) {
                            ensureSelected(book)
                            appState.addSelectedBooksToShelf(shelf.id)
                        }
                    }
                }
            }
            if case .shelf = appState.selectedSidebarItem {
                Button("シェルフから外す") {
                    ensureSelected(book)
                    appState.removeSelectedBooksFromRemovableShelf()
                }
            }
        }
        Divider()
        Button("Finder で表示") {
            guard let path = book.path, !path.isEmpty else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        .disabled(!enabled)
        Button("ビューアで開く") {
            appState.openBooks([book])
        }
        .disabled(!enabled)
        // B24: 単一選択時のみ。拡張子なしファイル名をクリップボードへ。
        Button("ファイル名をコピー") {
            guard let path = book.path else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(FileNameUtil.withoutExtension(path: path), forType: .string)
        }
        .disabled(!enabled || book.path == nil || appState.selectedBookIDs.count > 1)
        Divider()
        // Task 6: context menu の keyboardShortcut 表記削除。
        // ショートカット動作は main menu (FileCommands) の定義で維持する。
        Button("ファイル名を変更…") {
            ensureSelected(book)
            showRenameSheet()
        }
        .disabled(!enabled)
        Button("ファイルを移動…") {
            ensureSelected(book)
            moveSelectedBooks()
        }
        .disabled(!enabled || appState.displayedSelectedBooks.isEmpty)
        Button("ファイルを再指定…") {
            ensureSelected(book)
            relinkSingleBook(book)
        }
        .disabled(!enabled)
        Divider()
        Button("ライブラリから削除") {
            ensureSelected(book)
            guard let db = appState.database else { return }
            let ids = Array(appState.selectedBookIDs)
            BookDeleteCommand.deleteFromLibrary(
                bookIDs: ids,
                database: db,
                bundleURL: appState.bundleURL,
                appState: appState,
                undoManager: undoManager
            )
        }
        .disabled(!enabled)
        Button("ファイルをゴミ箱に移動…") {
            ensureSelected(book)
            guard let db = appState.database else { return }
            let books = appState.displayedSelectedBooks.compactMap { b -> (id: Int, url: URL)? in
                guard let path = b.path, !path.isEmpty else { return nil }
                return (id: b.id, url: URL(fileURLWithPath: path))
            }
            guard !books.isEmpty else { return }
            let removed = BookDeleteCommand.moveToTrash(
                books: books,
                database: db,
                bundleURL: appState.bundleURL
            )
            if !removed.isEmpty {
                do { try appState.refreshDisplayedBooks() }
                catch { appState.error = .unexpected(error) }
            }
        }
        .disabled(!enabled)
    }

    /// 「並び替え」サブメニュー。Cell / 余白いずれの context menu からも常に enabled。
    @ViewBuilder
    private func sortSubMenu() -> some View {
        if let settings = appState.librarySettings {
            Menu("並び替え") {
                GridSortContextMenu(settings: settings) {
                    appState.refreshSortedDisplayedBooks()
                }
            }
        }
    }

    /// ⌘-click: toggle this book in selectedBookIDs.
    private func toggleSelection(book: BookRow) {
        if appState.selectedBookIDs.contains(book.id) {
            appState.selectedBookIDs.remove(book.id)
            if appState.selectedBook?.id == book.id {
                if let firstID = appState.selectedBookIDs.first,
                   let other = appState.sortedDisplayedBooks.first(where: { $0.id == firstID }) {
                    appState.selectedBook = other
                } else {
                    appState.selectedBook = nil
                }
            }
        } else {
            appState.selectedBookIDs.insert(book.id)
            appState.selectedBook = book
            anchorBookID = book.id
        }
    }

    /// ⇧-click: range select from anchor to this book.
    private func rangeSelect(to book: BookRow) {
        let books = appState.sortedDisplayedBooks
        guard let anchor = anchorBookID,
              let anchorIdx = books.firstIndex(where: { $0.id == anchor }),
              let clickedIdx = books.firstIndex(where: { $0.id == book.id }) else {
            // No anchor or anchor not in displayedBooks — fall through to single replace
            replaceSelection(book: book)
            return
        }
        let lo = min(anchorIdx, clickedIdx)
        let hi = max(anchorIdx, clickedIdx)
        appState.selectedBookIDs = Set(books[lo...hi].map(\.id))
        appState.selectedBook = book
    }

    /// Single-tap handler: branches on currentModifiers (continuously tracked via NSEvent monitor).
    private func handleGridClick(book: BookRow) {
        if currentModifiers.contains(.command) {
            toggleSelection(book: book)
        } else if currentModifiers.contains(.shift) {
            rangeSelect(to: book)
        } else {
            replaceSelection(book: book)
        }
    }

    /// Phase 2.5k T3rev3: 単一選択 + anchor 更新 + scrollTo の共通処理。
    /// 矢印 navigation / 先頭・末尾ジャンプ / PageUp/Down で共有される。
    private func selectAndScrollGrid(books: [BookRow], targetIndex: Int, scrollProxy: ScrollViewProxy) {
        let target = books[targetIndex]
        appState.selectedBookIDs = [target.id]
        appState.selectedBook = target
        anchorBookID = target.id
        scrollProxy.scrollTo(target.id, anchor: .center)
    }

    /// Phase 2.5k T3rev2: 選択中の books (or fallback to anchor) を外部 viewer で開く。
    /// Enter キー (grid)、および NSTableView の Return キー経由で共有される。
    private func openSelectedBooks() {
        let books = appState.sortedDisplayedBooks
        let selected = books.filter { appState.selectedBookIDs.contains($0.id) }
        let openTargets: [BookRow]
        if !selected.isEmpty {
            openTargets = selected
        } else if let anchor = anchorBookID, let book = books.first(where: { $0.id == anchor }) {
            openTargets = [book]
        } else {
            openTargets = []
        }
        appState.openBooks(openTargets)
    }

    /// Plain click: replace selection.
    private func replaceSelection(book: BookRow) {
        appState.selectedBookIDs = [book.id]
        appState.selectedBook = book
        anchorBookID = book.id
    }

    private var gridColumns: [GridItem] {
        let size = appState.librarySettings?.gridItemSize ?? 160
        // R1-2-v3: minimum/maximum を同値に固定することで slider 連続値変化が直接 cell size に反映される。
        // .adaptive(minimum:) のみだと列数変化閾値までセルが伸縮して slider 変化が見えない。
        return [GridItem(.adaptive(minimum: size, maximum: size), spacing: 16)]
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { appState.error != nil },
            set: { if !$0 { appState.error = nil } }
        )
    }

    /// If the right-clicked book isn't already in selectedBookIDs, replace selection with just this book.
    private func ensureSelected(_ book: BookRow) {
        if !appState.selectedBookIDs.contains(book.id) {
            appState.selectedBookIDs = [book.id]
            appState.selectedBook = book
        }
    }

    @ViewBuilder
    private func ratingMenu(forContextBook book: BookRow) -> some View {
        Menu("レート") {
            Button("レートなし") {
                ensureSelected(book)
                appState.setRatingForSelected(0)
            }
            ForEach(1...5, id: \.self) { rating in
                Button(String(repeating: "★", count: rating)) {
                    ensureSelected(book)
                    appState.setRatingForSelected(rating)
                }
            }
        }
    }

    @ViewBuilder
    private func typeMenu(forContextBook book: BookRow) -> some View {
        Menu("種類") {
            ForEach(0...5, id: \.self) { typeID in
                Button(typeLabel(typeID)) {
                    ensureSelected(book)
                    appState.setBookTypeForSelected(typeID)
                }
            }
        }
    }

    private func typeLabel(_ id: Int) -> String {
        appState.librarySettings?.bookTypeLabel(id) ?? BookTypeLabel.displayLabel(for: id)
    }

    /// Opens the rename sheet for the currently selected books.
    private func showRenameSheet() {
        let books = appState.displayedSelectedBooks
        guard !books.isEmpty else { return }
        renameSelection = BookRenameSelection(books: books)
    }

    /// Runs the move-files flow for the currently selected books.
    private func moveSelectedBooks() {
        guard let db = appState.database else { return }
        let books = appState.displayedSelectedBooks.compactMap { row -> (id: Int, sourceURL: URL)? in
            guard let path = row.path else { return nil }
            return (id: row.id, sourceURL: URL(fileURLWithPath: path))
        }
        guard !books.isEmpty else { return }
        BookMoveCommand.runMoveFlow(books: books, database: db)
        try? appState.refreshDisplayedBooks()
    }

    @ViewBuilder
    private var relinkSheetContent: some View {
        if let db = appState.database {
            RelinkSheet(database: db, onApplied: {
                try? appState.refreshDisplayedBooks()
            }, afterRelink: { bookID, refreshUI in
                // Review follow-up Important #4: RelinkSheet の単冊/フォルダ一括リマップ両方に
                // サーバ側 relink と同じ表紙・ページ数追従を効かせる。
                // Codex review #3 (G21 followup): 一括リマップは refreshUI=false で per-book refresh
                // を抑止（末尾 onApplied で 1 回）。単冊は true。
                await appState.refreshCoverAndPageCount(afterRelinkOf: bookID, refreshUI: refreshUI)
            })
        }
    }

    /// 単一本のファイルを再指定する（ファイル移動なし、DB パスとハッシュを更新）。
    private func relinkSingleBook(_ book: BookRow) {
        guard let db = appState.database else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "「\(book.title)」 にリンクするファイルを選択してください。")
        if let cur = book.path {
            panel.directoryURL = URL(fileURLWithPath: cur).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try db.relinkBook(id: book.id, newPath: url.path(percentEncoded: false))
            try? appState.refreshDisplayedBooks()
            // Review follow-up Important #4: relink 後に表紙・ページ数をサーバ側 relink と
            // 同様に追従させる（失敗は best-effort・relink 自体の成否には影響しない）。
            Task { @MainActor in
                await appState.refreshCoverAndPageCount(afterRelinkOf: book.id)
                try? appState.refreshDisplayedBooks()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "再リンクに失敗しました")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

/// G76: 検索欄の書き間違いの文の行（一覧の上に小さく出す。モーダルにしない）。
/// 文は `SearchQueryError.localizedMessage` で訳済みなので、そのまま出す。
/// クリックは下の一覧へ通す（`allowsHitTesting(false)`）。そのためツールチップは出せないので、文は切らずに折り返して全部出す
/// （中身は利用者の書いた 1 項〔1 項 256 文字・全体 1,024 文字まで〕なので、行は高々十数行）。
/// G76 Task 6: リモートの一覧（`RemoteLibraryView`）でも同じ見た目で使う。
struct SearchErrorRow: View {
    let message: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.orange)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 520, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.thinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.secondary.opacity(0.3)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: message))
        .allowsHitTesting(false)
    }
}
