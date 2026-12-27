// SPDX-License-Identifier: MIT
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LibraryStore
import AppCore
import ImageCache
import ArchiveAdapter

/// G4a: 外部表紙のクロップシートを `.sheet(item:)` で駆動するための下書き（画像＋バイト）。
struct ExternalCoverDraft: Identifiable {
    let id = UUID()
    let image: NSImage
    let data: Data
}

/// G50: 動画のシーン選択シートを `.sheet(item:)` で出すためのラッパ。
private struct VideoSceneDraft: Identifiable {
    let id = UUID()
    let url: URL
}

struct DetailPaneView: View {
    let books: [BookRow]                    // was appState.displayedSelectedBooks
    let librarySettings: LibrarySettings?   // was appState.librarySettings
    let bundleURL: URL                      // was appState.bundleURL
    let loader: ThumbnailLoader?
    let canEdit: Bool                       // local = true
    /// G10: 詳細ペインの表紙表示トグル。per-browser（呼び出し側が自身の状態を注入）・既定 true。
    var showCover: Bool = true
    /// 「Finder で表示」ボタンの表示可否。リモートはローカルにファイルが無いため false。
    var canShowFinder: Bool = true
    /// リモートのファイル拡張子（"zip"/""=フォルダ/nil=不明）。path が秘匿のリモートで
    /// 「ファイル形式」を表示するためサーバ由来の拡張子を注入する（ローカルは nil で path 由来）。
    var remoteFileExtension: String? = nil
    /// G12b-3a: リモートの表示用ファイル名（拡張子込み）。path が秘匿のリモートで「ファイル名」行＋
    /// コピー ボタンを出すために `BookDetailDTO.filename` を注入する（ローカルは nil で行自体を出さない）。
    var remoteFilename: String? = nil
    /// 4.2c-9: レートの編集可否（canEdit と分離・リモート R でも可＝共有評価）。nil なら canEdit 連動。
    var ratingEditable: Bool? = nil
    /// 4.2c-9: リモートのレート専用適用（R 可・(rating, bookIDs)）。nil ならローカル patch 経路。
    var onSetRating: ((Int, [Int]) -> Void)? = nil
    /// 4.2c-9: 未読の編集可否（canEdit と分離・リモート R でも可＝共有閲覧状態）。nil なら canEdit 連動。
    var unseenEditable: Bool? = nil
    /// 4.2c-9: リモートの未読専用適用（R 可・(unseen, bookIDs)）。nil ならローカル patch 経路。
    var onSetUnseen: ((Bool, [Int]) -> Void)? = nil
    /// 読む方向ピッカーの編集可否。canEdit と独立（R/O リモートでも /direction 経由で変更可）。
    var directionEditable: Bool = true
    /// 単一ブック時の読む方向変更を専用ルートへ流す closure（リモートは /direction へ）。
    /// nil ならローカル従来どおり onApplyPatch（DB 直書き）へフォールバック。
    var onSetPageDirection: ((Int, PageDirection?) -> Void)? = nil
    let onApplyPatch: (Int, BookPatch) -> Void          // was applyPatch(bookID:patch:undoManager:)
    let onApplyPatchMulti: ([Int], BookPatch) -> Void   // was applyPatch(bookIDs:patch:undoManager:)
    let onSetCover: (String?, Int) async throws -> Void  // was setCoverImageName(_:for:undoManager:)
    let onClearCrop: (Int) -> Void                      // was updateBookCoverCropRect(id:json:nil)+refresh
    let onSetCrop: (Int, String) -> Void                // was updateBookCoverCropRect(id:json:<json>)+refresh
    let onJump: (DetailField, String) -> Void           // was jumpToFilterOrSearch(field:value:)
    let onError: (AppError) -> Void                     // was appState.error = <AppError>
    /// Optional cover-image provider for remote (read-only) clients.
    /// When non-nil, called instead of `loader` to fetch the cover NSImage over HTTP.
    /// Defaults to nil — local callers omit this and stay on the `loader` path.
    var coverImage: ((Int) async -> NSImage?)? = nil
    /// 4.2c-6b: リモート表紙編集用の注入（nil=ローカル＝従来 CoverPickerSheet）。
    var remoteCoverCandidates: ((Int) async -> [String])? = nil
    var remoteEntryImage: ((Int, String) async -> NSImage?)? = nil
    /// G4a: 外部画像を表紙に設定（imageData, crop, bookID）。ローカルのみ注入・リモート/オフラインは nil。
    var onSetExternalCover: ((Data, CGRect?, Int) async -> Void)? = nil
    /// G4b: 表紙書き込みごとに増える版数。詳細ペイン表紙ビューの identity に含め、
    /// メタ不変（外部画像の差し替え等）でも再描画/再取得させる。リモートは state.coverVersion を注入、
    /// ローカル/オフラインは 0 固定（従来挙動＝メタ変化で再描画）。
    var coverVersion: Int = 0
    /// G21 #5: 1 冊だけ表紙を今のファイルから作り直す（右クリック「表紙を再生成」）。
    /// nil ならメニュー項目自体が無効（オフライン等・編集不可の閲覧専用ビュー）。
    /// 外部表紙（@external）の本は呼び出し側で disabled にする（サーバ/ローカルいずれも no-op 規約）。
    var onRegenerateCover: ((Int) -> Void)? = nil
    /// G50: 動画の場面を表紙にする（秒, bookID）。ローカルのみ注入・リモート/オフラインは nil
    /// （シーン選択はローカルの本にだけ出す）。
    /// G54-S4: クロップは別経路（`onSetCrop`/`onClearCrop`）で書くため、ここは秒数のまま変えない
    /// （`CoverPickerSheet` の onPicked が cover 書き込みと crop 書き込みを分けているのと同じ形）。
    /// G54-S4 fixup（レビュー指摘 1）: `throws` にする。表紙の確定に失敗したのにクロップだけ
    /// 書く/消すことが無いよう、呼び出し側が `do/catch` でゲートできる必要がある
    /// （`CoverPickerSheet` の `onSetCover`＝`setCoverImageName` と同じ形）。
    var onSetVideoSceneCover: ((Double, Int) async throws -> Void)? = nil

    /// Bumped when title rejection happens, so EditableTextField gets a fresh
    /// @State and resets to the original (non-empty) title.
    @State private var titleResetTrigger: Int = 0
    /// Signal to start editing a specific field via Tab navigation.
    /// Parent sets this to the target field; the target's .onChange handler
    /// calls startEditing(), then parent resets to nil on the next runloop tick.
    @State private var requestedField: DetailField? = nil
    /// 現在編集中の field (= TabFocusController が Tab 消費判定に使う)。
    /// 各 field component が自身の `isEditing` の onChange で更新する。
    /// nil なら誰も編集していない = Tab pass-through。
    @State private var currentEditingField: DetailField? = nil
    /// requestedField が同じ値で連続 set されても各 field の onChange が発火するように
    /// bump される counter。advanceField/retreatField で +1 する。
    /// 旧実装は `requestedField = next; Task { requestedField = nil }` で nil リセット
    /// していたが、SwiftUI が同 runloop 内の `nil → X → nil` 変化を coalesce して
    /// onChange が発火しない race が Hackintosh で頻発 (2026-05-25 確認)。nil リセットを
    /// 撤去し、代わりに nonce 更新で「変化があった」ことを SwiftUI に伝える。
    @State private var requestedFieldNonce: Int = 0
    /// 表紙選択 sheet の表示フラグ (Task 8)
    @State private var showCoverPicker = false
    /// G50: 動画のシーン選択シート（`.sheet(item:)` 駆動＝提示時に必ず URL を持つ）。
    @State private var videoSceneDraft: VideoSceneDraft?
    /// G4a: 外部画像を表紙に設定する導線の state（D&D / NSOpenPanel → crop シート）。
    /// `.sheet(item:)` で駆動＝提示時に必ず画像を持つ（isPresented 方式の「初回だけ画像が出ない」レースを回避）。
    @State private var externalCoverDraft: ExternalCoverDraft?
    /// 表紙のファイルを選んだ順の番号。読み込みの間に別の本や別のファイルを選ぶと進み、古い読み込みの結果を捨てる。
    @State private var externalCoverRequest = 0
    /// 今の下書き（または読み込み中のファイル）を選んだときの本。
    @State private var externalCoverBookID: Int?
    @State private var externalCrop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var externalCropWidth: Double = 1.0
    @State private var externalCropHeight: Double = 1.0

    var body: some View {
        Group {
            if books.isEmpty {
                ContentUnavailableView(
                    "書籍が選択されていません",
                    systemImage: "book",
                    description: Text("グリッドから書籍を選択すると詳細が表示されます")
                )
            } else {
                ScrollView { content }
            }
        }
        .background(
            TabFocusController(
                currentEditingField: $currentEditingField,
                onTabNext: { from in advanceField(from: from) },
                onShiftTabPrev: { from in retreatField(from: from) }
            )
        )
        .onChange(of: books.map(\.id)) { _, ids in
            externalCoverRequest &+= 1
            // 選択が空になっただけなら下書きは残す（同じ本に戻れば続けられる）。別の本には使わせない。
            if !ids.isEmpty, ids != [externalCoverBookID] { externalCoverDraft = nil }
        }
        .onChange(of: currentEditingField) { old, new in
            TabFocusController.logger.info("currentEditingField: \(String(describing: old), privacy: .public) → \(String(describing: new), privacy: .public)")
        }
        .onChange(of: requestedField) { old, new in
            TabFocusController.logger.info("requestedField: \(String(describing: old), privacy: .public) → \(String(describing: new), privacy: .public)")
        }
    }

    @ViewBuilder
    private var content: some View {
        // Snapshot the selection at body-computation time so that closures
        // passed to editors capture these locals rather than reading from
        // appState dynamically. When a .id() teardown fires .onDisappear →
        // commit(), the closure still refers to the *old* selection — the
        // books that were selected when this body was last rendered — and
        // writes to the correct records even if the user has already clicked
        // a different book.
        let snapshotBooks = books
        let snapshotIsMulti = snapshotBooks.count > 1
        let snapshotSingleID: Int? = snapshotBooks.count == 1 ? snapshotBooks.first?.id : nil
        let snapshotIDs: [Int] = snapshotBooks.map(\.id)
        let fingerprint = snapshotIDs.sorted()

        VStack(alignment: .leading, spacing: 16) {
            if snapshotIsMulti {
                multiSelectHeader
                Divider()
            } else if let book = snapshotBooks.first {
                coverSection(
                    book: book,
                    unseenState: MixedValueState.from(snapshotBooks.map(\.unseen)),
                    onUnseenCommit: { newValue in
                        // 4.2c-9: リモートは未読専用 POST（R 可）、ローカルは patch 経路。
                        if let onSetUnseen {
                            onSetUnseen(newValue, snapshotIDs)
                        } else {
                            applyCaptured(newValue, patchKeyPath: \BookPatch.unseen,
                                          isMulti: snapshotIsMulti, singleID: snapshotSingleID, ids: snapshotIDs)
                        }
                    }
                )
                Divider()
            }

            // Status rows centered (rating + bookType).
            // Single-select の UnseenIndicator は coverSection 内へ移動済 (表紙下のページ数横)。
            // Multi-select は cover が無いのでここで併置する。
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Spacer()
                    StarRatingPicker(state: intState(\BookRow.rating)) { newValue in
                        // 4.2c-9: リモートはレート専用 POST（R 可）、ローカルは従来の patch 経路。
                        if let onSetRating {
                            onSetRating(newValue, snapshotIDs)
                        } else {
                            applyCaptured(newValue, patchKeyPath: \BookPatch.rating,
                                          isMulti: snapshotIsMulti, singleID: snapshotSingleID, ids: snapshotIDs)
                        }
                    }
                    .disabled(!(ratingEditable ?? canEdit))
                    if snapshotIsMulti {
                        UnseenIndicator(
                            state: MixedValueState.from(snapshotBooks.map(\.unseen))
                        ) { newValue in
                            // 4.2c-9: リモートは未読専用 POST（R 可）、ローカルは patch 経路。
                            if let onSetUnseen {
                                onSetUnseen(newValue, snapshotIDs)
                            } else {
                                applyCaptured(newValue, patchKeyPath: \BookPatch.unseen,
                                              isMulti: snapshotIsMulti, singleID: snapshotSingleID, ids: snapshotIDs)
                            }
                        }
                        .disabled(!(unseenEditable ?? canEdit))
                    }
                    Spacer()
                }
                HStack(spacing: 12) {
                    Spacer()
                    BookTypePicker(
                        state: intState(\BookRow.bookType),
                        settings: librarySettings
                    ) { newValue in
                        applyCaptured(newValue, patchKeyPath: \BookPatch.bookType,
                                      isMulti: snapshotIsMulti, singleID: snapshotSingleID, ids: snapshotIDs)
                    }
                    .disabled(!canEdit)
                    Spacer()
                }
                HStack(spacing: 12) {
                    Spacer()
                    // Phase 2.6b-2 D3: per-book page direction picker
                    let pageDirectionState: MixedValueState<PageDirection?> = MixedValueState.from(
                        snapshotBooks.map { $0.pageDirection }
                    )
                    PageDirectionPicker(state: pageDirectionState) { newValue in
                        applyPageDirectionCaptured(newValue, isMulti: snapshotIsMulti,
                                                   singleID: snapshotSingleID, ids: snapshotIDs)
                    }
                    .disabled(!directionEditable)
                    Spacer()
                }
            }

            Divider()

            // Title
            if !snapshotIsMulti, let book = snapshotBooks.first {
                titleFieldCaptured(book: book)
                // G13 F2a: book ID は readOnlyMetadata の「ファイル形式」の下に二段表示（編集不可）で出す。
            } else if snapshotIsMulti {
                titleDisabledRow
            }

            // Tag fields — closures capture snapshot vars so teardown commits
            // go to the correct books.
            // Content fields use settings-resolved labels so custom names are reflected in real time.
            let ls = librarySettings
            tagFieldCaptured(tag: "author",   label: String(localized: "作者"),         keyPath: \BookRow.author,    patchKeyPath: \BookPatch.author,    fieldID: .author,   snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)
            tagFieldCaptured(tag: "keywordA", label: ls?.label(for: .keywordA) ?? String(localized: "キーワード A"), keyPath: \BookRow.keywordA,  patchKeyPath: \BookPatch.keywordA,  fieldID: .keywordA, snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)
            tagFieldCaptured(tag: "keywordB", label: ls?.label(for: .keywordB) ?? String(localized: "キーワード B"), keyPath: \BookRow.keywordB,  patchKeyPath: \BookPatch.keywordB,  fieldID: .keywordB, snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)
            tagFieldCaptured(tag: "keywordC", label: ls?.stampLabel(for: .keywordC) ?? String(localized: "キーワード C"), keyPath: \BookRow.keywordC,  patchKeyPath: \BookPatch.keywordC,  fieldID: .keywordC, snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)
            tagFieldCaptured(tag: "genre",    label: ls?.label(for: .genre) ?? String(localized: "ジャンル"),     keyPath: \BookRow.genre,     patchKeyPath: \BookPatch.genre,     fieldID: .genre,    snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)
            tagFieldCaptured(tag: "neta",     label: ls?.label(for: .neta) ?? String(localized: "関連"),         keyPath: \BookRow.neta,      patchKeyPath: \BookPatch.neta,      fieldID: .neta,     snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)
            tagFieldCaptured(tag: "series",   label: String(localized: "シリーズ"),     keyPath: \BookRow.series,    patchKeyPath: \BookPatch.series,    clearFlagKeyPath: \BookPatch.clearSeries, fieldID: .series,   snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)

            // Volume (巻数) — Double? field, rendered as numeric TextField
            volumeFieldCaptured(snapshotIsMulti: snapshotIsMulti, snapshotSingleID: snapshotSingleID, snapshotIDs: snapshotIDs, fingerprint: fingerprint)

            // Memo (multi-line) — closure captures snapshot vars
            EditableTextEditor(
                label: "メモ",
                state: stringState(\BookRow.memo),
                onCommit: { newValue in
                    applyTextCaptured(newValue, patchKeyPath: \BookPatch.memo,
                                      isMulti: snapshotIsMulti, singleID: snapshotSingleID, ids: snapshotIDs)
                },
                fieldID: .memo,
                requestedField: requestedField,
                requestedFieldNonce: requestedFieldNonce,
                currentEditingField: $currentEditingField,
                isEditable: canEdit
            )
            .id("memo-\(fingerprint)")

            Divider()

            // Read-only metadata + Finder button (single only)
            if !snapshotIsMulti, let book = snapshotBooks.first {
                readOnlyMetadata(book: book)
                if canEdit && canShowFinder {
                    Divider()
                    Button {
                        revealInFinder(book: book)
                    } label: {
                        Label("Finder で表示", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
    }

    // MARK: - Tab navigation

    /// Advances focus to the next field in Tab order.
    /// requestedField = next + nonce += 1 で次 field の onChange を発火させる。
    /// nil リセットはしない (SwiftUI coalesce 回避)。
    private func advanceField(from current: DetailField) {
        let next = current.next
        TabFocusController.logger.info("advanceField: from=\(String(describing: current), privacy: .public) → requestedField=\(String(describing: next), privacy: .public), nonce=\(requestedFieldNonce + 1, privacy: .public)")
        requestedField = next
        requestedFieldNonce &+= 1
    }

    /// Retreats focus to the previous field in Shift+Tab order.
    private func retreatField(from current: DetailField) {
        let prev = current.previous
        TabFocusController.logger.info("retreatField: from=\(String(describing: current), privacy: .public) → requestedField=\(String(describing: prev), privacy: .public), nonce=\(requestedFieldNonce + 1, privacy: .public)")
        requestedField = prev
        requestedFieldNonce &+= 1
    }

    // MARK: - Captured helpers (closures carry snapshot IDs from content body)

    /// Tag field whose onCommit closure captures snapshot selection ids so
    /// teardown commits (.onDisappear) write to the correct books.
    /// clearFlagKeyPath: when non-nil and value is empty, uses the flag for explicit NULL
    /// (used for series field to support clearSeries).
    @ViewBuilder
    private func tagFieldCaptured(tag: String,
                                   label: String,
                                   keyPath: KeyPath<BookRow, String?>,
                                   patchKeyPath: WritableKeyPath<BookPatch, String?>,
                                   clearFlagKeyPath: WritableKeyPath<BookPatch, Bool>? = nil,
                                   fieldID: DetailField,
                                   snapshotIsMulti: Bool,
                                   snapshotSingleID: Int?,
                                   snapshotIDs: [Int],
                                   fingerprint: [Int]) -> some View {
        let state = stringState(keyPath)
        // Single-select のみ jump ボタンを表示 (multi-select では絞り込み対象が曖昧なため非表示)。
        // canEdit に関わらず表示する: jump-to-filter は read-only viewer も使える browse 機能。
        // BrowseField に対応する field → Browser pane filter を上書き、対応なし → searchQuery fallback
        let jumpHandler: ((String) -> Void)? = snapshotIsMulti ? nil : { [fieldID] jumpTag in
            onJump(fieldID, jumpTag)
        }
        EditableTextField(
            label: LocalizedStringKey(label),
            state: state,
            onCommit: { newValue in
                applyTextCaptured(newValue, patchKeyPath: patchKeyPath,
                                  clearFlagKeyPath: clearFlagKeyPath,
                                  isMulti: snapshotIsMulti, singleID: snapshotSingleID, ids: snapshotIDs)
            },
            fieldID: fieldID,
            requestedField: requestedField,
            requestedFieldNonce: requestedFieldNonce,
            currentEditingField: $currentEditingField,
            onJumpToFilter: jumpHandler,
            isEditable: canEdit
        )
        .id("tag-\(tag)-\(fingerprint)")
    }

    /// Volume field (巻数, Double?) whose onCommit closure captures snapshot selection ids.
    /// Rendered as a numeric TextField; empty input commits nil (clears volume).
    @ViewBuilder
    private func volumeFieldCaptured(snapshotIsMulti: Bool,
                                      snapshotSingleID: Int?,
                                      snapshotIDs: [Int],
                                      fingerprint: [Int]) -> some View {
        let values = books.map { $0.volume }
        let state: MixedValueState<Double?> = MixedValueState.from(values)
        VolumeEditorField(
            state: state,
            fieldID: .volume,
            requestedField: requestedField,
            requestedFieldNonce: requestedFieldNonce,
            currentEditingField: $currentEditingField,
            isEditable: canEdit,
            onCommit: { newValue in
                applyDoubleCaptured(newValue, patchKeyPath: \BookPatch.volume,
                                    isMulti: snapshotIsMulti, singleID: snapshotSingleID, ids: snapshotIDs)
            }
        )
        .id("volume-\(fingerprint)")
    }

    /// Title field whose onCommit closure captures the book id at body-render time.
    @ViewBuilder
    private func titleFieldCaptured(book: BookRow) -> some View {
        let capturedID = book.id
        EditableTextField(
            label: "タイトル",
            state: .unanimous(book.title),
            onCommit: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    // Reset error first so alert re-presents even if previous error was .titleRequired
                    DispatchQueue.main.async {
                        onError(.titleRequired)
                    }
                    titleResetTrigger &+= 1
                    return
                }
                onApplyPatch(capturedID, BookPatch(title: trimmed))
            },
            fieldID: .title,
            requestedField: requestedField,
            requestedFieldNonce: requestedFieldNonce,
            currentEditingField: $currentEditingField,
            isEditable: canEdit
        )
        .id("title-\(book.id)-\(titleResetTrigger)")
    }

    /// Apply a String? patch using captured selection ids (not live appState reads).
    /// Routes through PatchBooksCommand for Undo support (Task 15).
    /// When clearWhenEmpty is true and value is empty, uses clearSeries flag instead
    /// of storing empty string (enables explicit NULL for series field).
    private func applyTextCaptured(_ value: String,
                                    patchKeyPath: WritableKeyPath<BookPatch, String?>,
                                    clearFlagKeyPath: WritableKeyPath<BookPatch, Bool>? = nil,
                                    isMulti: Bool,
                                    singleID: Int?,
                                    ids: [Int]) {
        let patch: BookPatch
        if value.isEmpty, let clearKP = clearFlagKeyPath {
            // Explicit NULL clear via flag (series field)
            var p = BookPatch()
            p[keyPath: clearKP] = true
            patch = p
        } else {
            var p = BookPatch()
            p[keyPath: patchKeyPath] = value
            patch = p
        }
        if isMulti {
            onApplyPatchMulti(ids, patch)
        } else if let id = singleID {
            onApplyPatch(id, patch)
        }
    }

    /// Apply a patch using captured selection ids (Int/Bool fields; Text/Double have their
    /// own explicit-NULL clear-flag handling and stay separate).
    /// Routes through PatchBooksCommand for Undo support (Task 15).
    private func applyCaptured<T>(_ value: T,
                                  patchKeyPath: WritableKeyPath<BookPatch, T?>,
                                  isMulti: Bool,
                                  singleID: Int?,
                                  ids: [Int]) {
        var patch = BookPatch()
        patch[keyPath: patchKeyPath] = value
        if isMulti {
            onApplyPatchMulti(ids, patch)
        } else if let id = singleID {
            onApplyPatch(id, patch)
        }
    }

    /// Apply a PageDirection? patch using captured selection ids.
    /// nil value → clearPageDirection=true (explicit NULL; inherits global setting).
    /// non-nil → sets per-book override.
    private func applyPageDirectionCaptured(_ value: PageDirection?,
                                             isMulti: Bool,
                                             singleID: Int?,
                                             ids: [Int]) {
        let patch: BookPatch
        if let dir = value {
            patch = BookPatch(pageDirection: dir)
        } else {
            patch = BookPatch(clearPageDirection: true)
        }
        if isMulti {
            onApplyPatchMulti(ids, patch)
        } else if let id = singleID {
            if let onSetPageDirection {
                onSetPageDirection(id, value)
            } else {
                onApplyPatch(id, patch)
            }
        }
    }

    /// Apply a Double? patch using captured selection ids.
    /// Routes through PatchBooksCommand for Undo support (Task 15).
    /// nil value (empty input) uses clearVolume=true to explicitly set NULL in DB.
    private func applyDoubleCaptured(_ value: Double?,
                                      patchKeyPath: WritableKeyPath<BookPatch, Double?>,
                                      isMulti: Bool,
                                      singleID: Int?,
                                      ids: [Int]) {
        let patch: BookPatch
        if value == nil {
            // Explicit clear: use clearVolume flag to set NULL (not COALESCE no-op)
            patch = BookPatch(clearVolume: true)
        } else {
            var p = BookPatch()
            p[keyPath: patchKeyPath] = value
            patch = p
        }
        if isMulti {
            onApplyPatchMulti(ids, patch)
        } else if let id = singleID {
            onApplyPatch(id, patch)
        }
    }


    // MARK: - Sections

    @ViewBuilder
    private var multiSelectHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(books.count) 件選択中")
                .font(.headline)
            Text("変更は選択中の全件に適用されます")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func coverSection(
        book: BookRow,
        unseenState: MixedValueState<Bool>,
        onUnseenCommit: @escaping (Bool) -> Void
    ) -> some View {
        // 単一選択かどうかを判定 (複数選択時は context menu 全項目 disabled)
        let isSingleSelection = books.count == 1
        VStack(alignment: .center, spacing: 8) {
            // G10: 詳細ペインの表紙表示は per-browser の showCover でトグル可能（各ブラウザのツールバーボタン・既定 true）。
            // OFF のときは CoverImageView とその編集導線（contextMenu / sheet 群）をまとめて非表示にする。
            if showCover {
                CoverImageView(book: book, loader: loader, coverImage: coverImage, coverVersion: coverVersion)
                    .frame(maxWidth: 240, maxHeight: 340)
                    .contextMenu {
                        Button("表紙を編集") {
                            showCoverPicker = true
                        }
                        // G54-S4: 「表紙を編集」の可否は分類ではなく表紙候補を取り出せるかで決める
                        // （動画・txt・md・rtf など coverExtractor が nil を返す形式は押せない）。
                        .disabled(!isSingleSelection || !canEdit
                                  || !Self.canEditCover(path: book.path, remoteFileExtension: remoteFileExtension))
                        if onSetExternalCover != nil {
                            Button("外部画像を表紙に設定…") {
                                presentExternalImagePanel()
                            }
                            .disabled(!isSingleSelection || !canEdit)
                        }
                        // G50: 動画はページの概念が無いので「表紙を編集」の代わりにこちらを出す。
                        // G54-S4 smoke fix: 項目名を「シーンから表紙を選択…」に変更（出す条件は動画のみで変更なし）。
                        if onSetVideoSceneCover != nil, let videoURL = Self.videoSceneSourceURL(for: book) {
                            Button("シーンから表紙を選択…") {
                                videoSceneDraft = VideoSceneDraft(url: videoURL)
                            }
                            .disabled(!isSingleSelection || !canEdit)
                        }
                        Button("自動に戻す") {
                            Task {
                                // Phase 2.5g+h+i fixup v1: 表紙データを自動に戻すと同時に crop_rect も NULL に。
                                // cover write の成否に関わらず crop_rect は必ずクリアする（元の挙動）。
                                // CoverPickerSheet 経由とは異なり、こちらは try? で cover write を swallow し
                                // 常に onClearCrop まで到達する。
                                try? await onSetCover(nil, book.id)
                                onClearCrop(book.id)
                            }
                        }
                        // 既に自動 (coverImageName == nil) かつ crop_rect も nil の場合は完全に no-op のため disabled
                        .disabled(!isSingleSelection || !canEdit || (book.coverImageName == nil && book.coverCropRect == nil))
                        // G21 #5: 表紙を今のファイルから作り直す。外部表紙（@external）はサーバ/ローカル
                        // いずれも上書きしない規約のため、押しても何もしないより disabled にする。
                        Button("表紙を再生成") {
                            onRegenerateCover?(book.id)
                        }
                        .disabled(!isSingleSelection || !canEdit || onRegenerateCover == nil
                                  || CoverSource.isExternal(book.coverImageName))
                    }
                    .sheet(isPresented: $showCoverPicker) {
                        // 選択確定の共通処理（cover write→crop write の atomicity はローカル/リモート共通）。
                        let onPicked: (String, CGRect?) -> Void = { entry, cropRect in
                            Task {
                                await Self.applyPickedCover(
                                    entry: entry, cropRect: cropRect, bookID: book.id,
                                    setCover: onSetCover, setCrop: onSetCrop, clearCrop: onClearCrop,
                                    onError: onError)
                            }
                        }
                        // 4.2c-6b: remote プロバイダが注入されていればリモート用ピッカー、なければ従来ローカル。
                        if let cand = remoteCoverCandidates, let img = remoteEntryImage {
                            RemoteCoverPickerSheet(
                                book: book,
                                loadCandidates: { await cand(book.id) },
                                loadEntryImage: { await img(book.id, $0) },
                                onSelect: onPicked)
                        } else {
                            CoverPickerSheet(book: book, onSelect: onPicked)
                        }
                    }
                    // G4a: 外部画像ファイルの D&D（ローカル・単一選択・編集可のみ）。
                    .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                        guard onSetExternalCover != nil, canEdit, isSingleSelection else { return false }
                        return handleExternalImageDrop(providers: providers)
                    }
                    // G4a: 外部画像のクロップ → 表紙設定シート。
                    .sheet(item: $externalCoverDraft) { draft in
                        externalCropSheet(draft: draft, bookID: book.id)
                    }
                    .sheet(item: $videoSceneDraft) { draft in
                        VideoCoverPickerSheet(
                            url: draft.url,
                            // G54-S4: 場面（秒数）は従来どおり onSetVideoSceneCover へ。クロップは
                            // CoverPickerSheet の onPicked (:568-580) と同じ経路（onSetCrop/onClearCrop）
                            // で書く — AppState の中で database を直に叩く形にはしない。
                            // G54-S4 fixup（レビュー指摘 1）: CoverPickerSheet の onPicked (:573) と同じ
                            // ゲート。表紙の確定（handler）が失敗したら catch して return し、
                            // クロップは書かない/消さない（既存のクロップを誤って消さないため）。
                            onPicked: { seconds, cropRect in
                                videoSceneDraft = nil
                                let handler = onSetVideoSceneCover
                                let id = book.id
                                Task {
                                    do { try await handler?(seconds, id) } catch { return }
                                    if let cropRect {
                                        onSetCrop(id, BookRow.encodeCoverCropRect(cropRect))
                                    } else {
                                        onClearCrop(id)
                                    }
                                }
                            },
                            onCancel: { videoSceneDraft = nil }
                        )
                    }
            }
            HStack(spacing: 6) {
                UnseenIndicator(state: unseenState, onCommit: onUnseenCommit)
                    .disabled(!(unseenEditable ?? canEdit))   // 4.2c-9: 未読は R でも可
                if let pages = book.pages {
                    Text("\(pages) ページ")
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - G4a 外部画像 → 表紙

    /// D&D で受けた最初の画像ファイル URL を読み込みクロップシートを開く。非画像は無視。
    private func handleExternalImageDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) else {
            return false
        }
        let request = beginExternalCoverRequest()
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            DispatchQueue.main.async {
                loadExternalImage(from: url, request: request)
            }
        }
        return true
    }

    /// NSOpenPanel で画像ファイルを選び、クロップシートを開く。
    /// G50: この本が AVFoundation で開ける動画なら、その URL。そうでなければ nil。
    /// mkv・webm・avi は開けないので、シーン選択の導線自体を出さない。
    static func videoSceneSourceURL(for book: BookRow) -> URL? {
        guard let path = book.path else { return nil }
        let url = URL(fileURLWithPath: path)
        return VideoFrameExtractor.isSupported(url: url) ? url : nil
    }

    /// G54-S4: 「表紙を編集」を出してよいか。**分類ではなく抽出器の有無**で決める。
    /// 動画・txt・md・rtf は候補を取れないので押せない。zip 系・フォルダ・EPUB・PDF は押せる。
    /// 対応形式が増えたときに、ここを書き直さなくて済む形にしてある。
    ///
    /// 修正ラウンド2: リモートはサーバが本の場所を秘匿するため `path` が常に nil
    /// （`LibraryServerCore.makeBookDetailDTO` が `path: nil` を固定で入れる）。`path` だけで
    /// 判定すると、リモート書庫のすべての本で「表紙を編集」が押せなくなる（旧判定は「動画かどうか」で
    /// 場所が無ければ「動画でない＝有効」と扱われていたので気づかれなかった）。
    /// `remoteFileExtension` はサーバが別途返す拡張子（`BookDetailDTO.fileExtension`）を渡す。
    /// G64: ローカルの本は足した拡張子も含めて決める（足したアーカイブは押せる）。リモートの本は標準の表だけで決める
    /// （手元の一覧はサーバの一覧と一致しない。ArchiveAdapter を直接引く）。
    static func canEditCover(path: String?, remoteFileExtension: String? = nil,
                             userExtensions: UserExtensionMap = UserExtensionStore.shared.snapshot) -> Bool {
        if let path, !path.isEmpty {
            return BookExtractors.coverExtractor(for: URL(fileURLWithPath: path), userExtensions: userExtensions) != nil
        }
        guard let ext = remoteFileExtension else { return false }
        // 拡張子が空＝サーバ側のフォルダ本。フォルダは候補を返せるので押せるままにする
        // （実際に候補が空なら、従来どおりシートが「見つかりません」を出す）。
        if ext.isEmpty { return true }
        return ArchiveAdapter.coverExtractor(for: URL(fileURLWithPath: "x.\(ext)")) != nil
    }

    /// 「表紙を編集」で選んだ画像を表紙にし、確定できたときだけ切り抜きを書く（切り抜かなければ消す）。
    /// 画像として読めなければ理由を出す。ほかの失敗は黙って戻る。
    static func applyPickedCover(
        entry: String, cropRect: CGRect?, bookID: Int,
        setCover: (String?, Int) async throws -> Void,
        setCrop: (Int, String) -> Void,
        clearCrop: (Int) -> Void,
        onError: (AppError) -> Void
    ) async {
        do {
            try await setCover(entry, bookID)
        } catch CoverRefreshError.noCoverImage {
            onError(.unreadableCoverImage)
            return
        } catch {
            return
        }
        if let cropRect {
            setCrop(bookID, BookRow.encodeCoverCropRect(cropRect))
        } else {
            clearCrop(bookID)
        }
    }

    /// 表紙にできるファイル。PDF は 1 ページ目を画像にして使う。
    static let coverFileTypes: [UTType] = [.image, .pdf]

    /// 画像としても PDF としても開けないファイル。
    struct NotAnImage: Error {}

    /// ファイルの中身から切り抜きの下書きを作る。PDF は 1 ページ目の画像に直す（描けなければ `UndrawablePDF`）。
    /// 手元の書庫は受け取ったバイトを `thumbnail.jpg` に書きうるので、PDF のまま渡さない。
    static func externalCoverDraft(from data: Data) async throws -> ExternalCoverDraft {
        let bytes = try await RemoteCoverPayload.bytesToSend(for: data)
        guard let image = NSImage(data: bytes) else { throw NotAnImage() }
        return ExternalCoverDraft(image: image, data: bytes)
    }

    private func beginExternalCoverRequest() -> Int {
        externalCoverRequest &+= 1
        externalCoverBookID = books.first?.id
        return externalCoverRequest
    }

    private func presentExternalImagePanel() {
        let requestBeforePanel = externalCoverRequest
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.coverFileTypes
        // 番号は選んだ後に進める（キャンセルで、読み込み中のファイルを捨てない）。パネルの間に本が変わっていたら使わない。
        guard panel.runModal() == .OK, let url = panel.url, requestBeforePanel == externalCoverRequest else { return }
        loadExternalImage(from: url, request: beginExternalCoverRequest())
    }

    /// 選んだ・ドロップしたファイルを読み込み、クロップシートを開く。描けない PDF は理由を出し、画像でも PDF でもなければ no-op。
    private func loadExternalImage(from url: URL, request: Int) {
        Task { @MainActor in
            do {
                let data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: url) }.value
                let draft = try await Self.externalCoverDraft(from: data)
                guard request == externalCoverRequest else { return }
                externalCrop = CGRect(x: 0, y: 0, width: 1, height: 1)
                externalCropWidth = 1.0
                externalCropHeight = 1.0
                externalCoverDraft = draft   // .sheet(item:) が提示
            } catch is RemoteCoverPayload.UndrawablePDF {
                guard request == externalCoverRequest else { return }
                onError(.unusableCoverPDF)
            } catch {}
        }
    }

    /// 外部画像のクロップ → 「設定」で onSetExternalCover を呼ぶシート。draft は必ず画像を持つ。
    @ViewBuilder
    private func externalCropSheet(draft: ExternalCoverDraft, bookID: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("外部画像を表紙に設定")
                .font(.title2.bold())
            Text("表示する範囲を指定します（幅・高さで切り抜き量を調整。元のアーカイブは変更されません）")
                .font(.caption)
                .foregroundStyle(.secondary)
            // idealHeight が無いと、大きい窓でもシートが最小の高さで開く。
            CoverCropPicker(image: draft.image, normalizedRect: $externalCrop)
                .frame(minWidth: 420, minHeight: 160, idealHeight: 320)
            // CoverCropPicker は矩形の移動のみ。幅/高さはスライダで調整する（CoverPickerSheet と同方式）。
            HStack {
                Text("幅")
                Slider(value: $externalCropWidth, in: 0.1...1.0)
                    .onChange(of: externalCropWidth) { _, newValue in
                        var r = externalCrop
                        r.size.width = newValue
                        r.origin.x = min(r.origin.x, 1 - newValue)
                        externalCrop = r
                    }
            }
            HStack {
                Text("高さ")
                Slider(value: $externalCropHeight, in: 0.1...1.0)
                    .onChange(of: externalCropHeight) { _, newValue in
                        var r = externalCrop
                        r.size.height = newValue
                        r.origin.y = min(r.origin.y, 1 - newValue)
                        externalCrop = r
                    }
            }
            HStack {
                Button("リセット (全体)") {
                    externalCrop = CGRect(x: 0, y: 0, width: 1, height: 1)
                    externalCropWidth = 1
                    externalCropHeight = 1
                }
                Spacer()
            }
            HStack {
                Spacer()
                Button("キャンセル") { externalCoverDraft = nil }
                    .keyboardShortcut(.cancelAction)
                Button("設定") {
                    let data = draft.data
                    let crop = externalCrop
                    Task {
                        await onSetExternalCover?(data, crop, bookID)
                        // 送っている間に選び直した新しい下書きは閉じない。
                        if externalCoverDraft?.id == draft.id { externalCoverDraft = nil }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 380)
    }

    @ViewBuilder
    private var titleDisabledRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("タイトル").font(.caption).foregroundStyle(.secondary)
            Text("—")
                .foregroundStyle(.tertiary)
                .help("タイトルは複数選択時に編集できません")
        }
    }

    @ViewBuilder
    private func readOnlyMetadata(book: BookRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            dateRow(label: "登録した日", date: book.dateAdded)
            dateRow(label: "最後に読んだ日", date: book.playDate)
            fieldRow(label: "ファイル形式", value: fileFormatLabel(book))
            // G12b-3a: リモートは path が秘匿のため、サーバ由来の filename があれば「ファイル名」行＋
            // コピー ボタンを表示する（read・全 tier）。ローカルは remoteFilename が nil なので出さない。
            if let remoteFilename, !remoteFilename.isEmpty {
                filenameRow(remoteFilename)
            }
            // G13 F2a: app-global トグル ON 時のみ book ID を二段表示（編集不可・コピー可・ファイル形式の下）。
            if ViewerSettings.shared.showBookIDInDetail {
                fieldRow(label: "ID", value: "\(book.id)")
            }
        }
    }

    /// G12b-3a: 「ファイル名」行＋クリップボードへコピーする ボタン（ローカル B24 のファイル名コピー相当）。
    @ViewBuilder
    private func filenameRow(_ filename: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("ファイル名").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(filename).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(filename, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("ファイル名をコピー")
            }
        }
    }

    @ViewBuilder
    private func fieldRow(label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func dateRow(label: LocalizedStringKey, date: Date?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            if let d = date {
                Text(d, format: .dateTime.year().month().day())
            } else {
                Text("—").foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - State helpers

    /// Maps a `String?` BookRow field to a `MixedValueState<String>` for the editor.
    /// `nil` and `""` both render as empty TextField — the distinction is not preserved.
    /// Combined with the COALESCE-based UPDATE in Database.updateBook (which treats nil
    /// patch values as "leave unchanged"), this means a user cannot clear a tag/keyword
    /// field back to SQL NULL through the editor — they can only replace its content.
    /// Documented limitation; resolution tracked as a follow-up in Tables.swift.
    private func stringState(_ kp: KeyPath<BookRow, String?>) -> MixedValueState<String> {
        let values = books.map { $0[keyPath: kp] ?? "" }
        return MixedValueState.from(values)
    }

    private func intState(_ kp: KeyPath<BookRow, Int>) -> MixedValueState<Int> {
        MixedValueState.from(books.map { $0[keyPath: kp] })
    }

    private func fileFormatLabel(_ book: BookRow) -> String {
        // リモートは path が nil（秘匿）なのでサーバ由来の拡張子を優先。ローカルは path から算出。
        let ext: String
        if let remoteFileExtension {
            ext = remoteFileExtension
        } else if let path = book.path {
            ext = (path as NSString).pathExtension.lowercased()
        } else {
            return "—"
        }
        switch ext {
        case "zip": return String(localized: "Zip アーカイブ")
        case "rar": return String(localized: "RAR アーカイブ")
        case "7z":  return String(localized: "7z アーカイブ")
        case "":    return String(localized: "フォルダ")
        default:    return ".\(ext)"
        }
    }

    private func revealInFinder(book: BookRow) {
        guard let path = book.path, !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

// CoverImageView preserved as private nested type.
private struct CoverImageView: View {
    let book: BookRow
    let loader: ThumbnailLoader?
    /// Optional remote cover provider. When non-nil, used instead of `loader`.
    let coverImage: ((Int) async -> NSImage?)?
    /// 表紙書き込みごとに増える版数。メタ不変（外部画像差し替え等）でも再描画/再取得させる。
    var coverVersion: Int = 0
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image = image {
                Image(decorative: BookCell.croppedImage(image, rect: book.coverCropRect), scale: 1.0)
                    .resizable().aspectRatio(contentMode: .fit)
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.15))
                    .aspectRatio(1.4, contentMode: .fit)
                    .overlay(
                        Image(systemName: "book.closed")
                            .resizable()
                            .scaledToFit()
                            .padding(30)
                            .foregroundStyle(.secondary)
                    )
            }
        }
        // coverImageName / cover_crop_rect / coverVersion 変化時に view identity を更新して SwiftUI に強制再描画させる。
        // .task(id:) だけでは @State image 更新後も view が skip される場合がある。
        // coverVersion は外部表紙の差し替え等でメタが不変でも再取得を促す（G4b stale 修正）。
        .id(book.coverRenderIdentity(coverVersion: coverVersion))
        .task(id: book.coverFetchIdentity(coverVersion: coverVersion)) {
            if let coverImage {
                // Remote path: fetch NSImage via injected provider, convert to CGImage.
                let nsImage = await coverImage(book.id)
                image = nsImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            } else {
                // Local path: use ThumbnailLoader (unchanged behavior).
                image = await loader?.thumbnail(for: book.id, maxPixelSize: 600)
            }
        }
    }
}
