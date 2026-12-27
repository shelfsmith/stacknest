// SPDX-License-Identifier: MIT
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AppCore
import RemoteClient

struct SettingsView: View {
    @Bindable var settings: ViewerSettings
    @Environment(\.openWindow) private var openWindow
    @AppStorage(StartupMode.userDefaultsKey) private var startupRaw: String = StartupMode.default.rawValue
    @AppStorage(StartupMode.fixedLibraryURLKey) private var fixedURLString: String = ""
    // @AppStorage で UserDefaults を直接観察。NSAlert suppression checkbox 経由で
    // UserDefaults が変更されても KVO で自動再描画され、Settings の Toggle と同期する。
    @AppStorage(AppPreferences.confirmDeleteFromLibraryKey) private var confirmDeleteFromLibrary: Bool = true

    /// Phase 2.5g+h+i fixup v3 micro-fix: 厚い本判定閾値 TextField の入力中表示。
    /// TextField(value:format:) を直接使うと内容長で intrinsic content size が変動し
    /// HStack の他要素を押し出す (smoke v4 自由記載)。`text:` に切り替えて文字数を 3 桁
    /// (= 100 まで) に強制し、確定時に Int 変換 + setter clamp で同期する。
    @State private var thresholdInput: String = ""

    /// Phase G3a: リモートキャッシュ使用量の表示テキスト（onAppear / クリア後に更新）。
    @State private var cacheUsageText = "—"

    /// 現在表示中の設定タブ (0=一般 / 1=表示 / 2=取り込み / 3=内蔵ビューア)。
    /// SettingsWindowFixedSize にこの値を渡してタブ切替時に updateNSView を再発火させ、
    /// window 高さをアクティブタブのフィット高さに追従させる (TabView は active page のみ
    /// mount するため、最初のタブの高さに固定すると他タブで clip / 余白が生じる)。
    /// DEFAULT-OPEN = 一般 tab (tag=0)。
    @State private var settingsTab = 0
    /// tab 3（内蔵ビューア）の高さ再測を発火させる単調カウンタ。値そのものに意味はなく、
    /// キー割り当ての節を開閉するたびに `onHeightChange` から `&+=1` されるだけの通知トークン。
    @State private var keyHeightRevision = 0

    /// LocalControlController を @State で保持して observation に載せる（一般タブの「ローカルコントロール」の節用）。
    @State private var localControl = LocalControlController.shared

    /// 「ローカルコントロールを許可」の Toggle / 再生成後の body 再評価用トークン。
    @State private var localControlRefresh = UUID()
    /// G60 v3: 「外部ビューア」の節の状態の行（`refreshViewerSupportLine` が入れる。nil なら出さない）。
    @State private var viewerSupportLine: String?
    /// 「これまでの券を無効にする…」の確認を出しているか。
    @State private var confirmsTicketInvalidation = false
    /// G64: 足した拡張子（「拡張子」の行とシート・種類ごとの行の説明）。
    @State private var extensionsModel = UserExtensionSettingsModel()
    @State private var showExtensionsSheet = false

    /// 各 row の左端ラベル幅 (px)。caption の indent もこの値+spacing で揃える。
    /// 「指定ライブラリ」(7文字) 等の最長ラベルを 1 行に収める想定で 110pt。
    private let labelColumnWidth: CGFloat = 110

    var body: some View {
        TabView(selection: $settingsTab) {
            // MARK: - Tab 1: 一般（ローカルコントロールを統合）
            Form {
                // localControlRefresh を body で読むことで、Toggle/再生成後の UUID 更新で再評価される。
                let _ = localControlRefresh
                Section("起動時") {
                    let startupMode = StartupMode(rawValue: startupRaw) ?? .default
                    Picker(selection: Binding(
                        get: { startupMode },
                        set: { startupRaw = $0.rawValue }
                    )) {
                        Text("タイトル画面を表示").tag(StartupMode.titleScreen)
                        Text("前回開いていたライブラリを開く").tag(StartupMode.lastOpened)
                        Text("指定ライブラリを毎回開く").tag(StartupMode.fixedLibrary)
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    // 「指定ライブラリ」row は常に表示し、選択モード以外では grey out する。
                    // 動的に row を出し入れすると window 高さが変わって smoke v14 で scrollbar が出たため、
                    // 静的 UI にして window max height を固定化する。
                    // .disabled() は button にしか visual grey out を伝播しないので、Text も含めて
                    // 半透明化するため .opacity を併用 (smoke v15 で label / path text が黒のまま残ったため)。
                    pathSettingsRow(
                        label: "指定ライブラリ",
                        pathString: fixedURLString.isEmpty ? "" : (URL(string: fixedURLString)?.path(percentEncoded: false) ?? fixedURLString),
                        placeholder: "ライブラリを選択してください",
                        onChoose: { chooseFixedLibrary() }
                    )
                    .disabled(startupMode != .fixedLibrary)
                    .opacity(startupMode == .fixedLibrary ? 1.0 : 0.4)
                }

                // G69: 自動アップデート（Sparkle）の設定。
                UpdateSettingsSection()

                Section("操作") {
                    Toggle("ライブラリから削除前に確認ダイアログを表示", isOn: $confirmDeleteFromLibrary)
                }

                Section("初回ウィザード") {
                    Button("初回ウィザードを表示") {
                        AppPreferences.hasCompletedFirstRunWizard = false
                        openWindow(id: "wizard")
                    }
                }

                Section("ローカルコントロール（CLI / MCP）") {
                    Toggle("ローカルコントロールを許可（127.0.0.1）", isOn: Binding(
                        get: { ServerPreferences.localAutomationEnabled() },
                        set: { on in
                            ServerPreferences.setLocalAutomationEnabled(on)
                            localControl.reload()
                            localControlRefresh = UUID()
                        }))
                    if ServerPreferences.localAutomationEnabled() {
                        HStack {
                            Circle()
                                .fill(localControl.isRunning ? .green : .secondary)
                                .frame(width: 8, height: 8)
                            Text(localControl.isRunning ? "稼働中（127.0.0.1）" : "停止中")
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("ポート")
                            Spacer()
                            Text(String(ServerPreferences.localControlPort())).monospacedDigit().foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("トークン")
                            Spacer()
                            ConcealedTokenText(token: ServerPreferences.localControlToken())
                            Button("コピー") {
                                TokenPasteboard.copy(ServerPreferences.localControlToken())
                            }
                            Button("再生成") {
                                _ = ServerPreferences.regenerateLocalControlToken()
                                localControl.reload()
                                localControlRefresh = UUID()
                            }
                        }
                        Text("同じ Mac の CLI `stacknest-cli` は自動接続します。ネットワークには公開されません。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("一般", systemImage: "power")
            }
            .tag(0)

            // MARK: - Tab 2: 取り込み
            Form {
                Section("書籍追加時の挙動") {
                    Toggle("本の種類を自動分類する", isOn: $settings.autoClassifyEnabled)
                    HStack {
                        Text("厚い本判定閾値 (ページ数)")
                        Spacer()
                        TextField("", text: $thresholdInput)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .lineLimit(1)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                            .onChange(of: thresholdInput) { _, newValue in
                                // 数字以外を弾く + 最大 3 文字に強制
                                // (5...100 範囲なので 3 桁あれば十分、layout 崩れを物理的に防ぐ)
                                let cleaned = String(newValue.filter(\.isNumber).prefix(3))
                                if cleaned != newValue {
                                    thresholdInput = cleaned
                                }
                            }
                            .onSubmit { commitThresholdInput() }
                        Stepper(
                            "",
                            value: $settings.thickBookThreshold,
                            in: 5...100,
                            step: 1
                        )
                        .labelsHidden()
                    }
                    .disabled(!settings.autoClassifyEnabled)
                    .opacity(settings.autoClassifyEnabled ? 1.0 : 0.5)
                    .onAppear { thresholdInput = String(settings.thickBookThreshold) }
                    .onChange(of: settings.thickBookThreshold) { _, newValue in
                        // Stepper 経由などで設定値が変わった場合に TextField を同期
                        let synced = String(newValue)
                        if thresholdInput != synced {
                            thresholdInput = synced
                        }
                    }
                    Text("OFF にすると、フォルダは画像セット、それ以外は厚い本として登録されます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    // G54-S4 Task 8: EPUB の題名を使うか。自動分類とは独立の取り込み設定。
                    Toggle("EPUB の題名を使う", isOn: $settings.preferEPUBTitle)

                    Text("EPUB に題名があればそれを使います。既定ではファイル名から作った題名を使います。取り込むときにだけ効きます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("取り込み", systemImage: "tray.and.arrow.down")
            }
            .tag(2)

            // MARK: - Tab 3: 表示
            Form {
                Section("ビューア") {
                    Picker("画像（アーカイブ・フォルダ・PDF・画像ファイル）",
                           selection: $settings.useBuiltInImageViewer) {
                        Text("内蔵").tag(true)
                        Text("外部").tag(false)
                    }
                    .pickerStyle(.radioGroup)

                    Picker("電子書籍（EPUB）", selection: $settings.useBuiltInEPUBViewer) {
                        Text("内蔵").tag(true)
                        Text("外部").tag(false)
                    }
                    .pickerStyle(.radioGroup)

                    Text("動画とテキスト（txt・md・rtf）は内蔵ビューアで開けないため、常に外部ビューアで開きます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("リモート閲覧は内蔵ビューアで表示されます。ただし「StackNest と読書位置を同期する」が ON で、画像を外部ビューアで開く設定なら、ページで読む本は外部ビューアで開きます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("詳細ペイン") {
                    Toggle("詳細ペインに book ID を表示", isOn: $settings.showBookIDInDetail)
                }

                Section("外部ビューア") {
                    viewerSettingsRow(
                        label: Text("デフォルト"),
                        caption: Text("各種類別ビューアが未設定の book はこの設定で開かれます。"),
                        path: settings.externalViewerAppPath,
                        onChoose: { chooseDefaultViewer() },
                        onReset: settings.externalViewerAppPath != nil
                            ? { settings.externalViewerAppPath = nil }
                            : nil
                    )
                    ForEach(BookCategory.allCases, id: \.self) { category in
                        viewerSettingsRow(
                            label: Text(category.displayName),
                            // G64: 足した拡張子を後ろに付ける（記号と拡張子だけなので訳さない）。
                            caption: Text(verbatim: extensionsModel.hint(for: category)),
                            path: settings.categoryViewerPaths[category],
                            onChoose: { chooseCategoryViewer(category) },
                            onReset: settings.categoryViewerPaths[category] != nil
                                ? { settings.categoryViewerPaths.removeValue(forKey: category) }
                                : nil
                        )
                    }
                    // G54-S2b: EPUB だけ別のアプリを指定できる（`BookCategory` は EPUB と PDF を
                    // まとめて「テキスト」に入れるため、種類別の行では分けられない）。
                    // smoke のコメント: フォールバック先は既定のみ（`.text` は経由しない）ため、
                    // 説明は他の行と同じく拡張子の表示に揃える。
                    viewerSettingsRow(
                        label: Text("電子書籍"),
                        caption: Text(".epub"),
                        path: settings.epubViewerAppPath,
                        onChoose: { chooseEPUBViewer() },
                        onReset: settings.epubViewerAppPath != nil
                            ? { settings.epubViewerAppPath = nil }
                            : nil
                    )
                    // G64: 標準にない拡張子を足し、種類を選ぶ。一覧は節に並べずシートで出す
                    // （設定の窓はタブの中身の高さに合わせて伸びるので、29 行以上を並べると画面より高くなる）。
                    extensionsRow
                    // G60: 対応した外部ビューアと読書位置を同期する。切り替えたら 127.0.0.1 の口を組み直す
                    // （ローカルコントロールが OFF でも、ON のあいだは本専用トークンだけの形で動かす）。
                    Toggle("StackNest と読書位置を同期する（対応アプリのみ）", isOn: Binding(
                        get: { settings.syncsReadingPositionWithExternalViewer },
                        set: { on in
                            settings.syncsReadingPositionWithExternalViewer = on
                            localControl.reload()
                        }))
                    Text("対応した外部ビューアが、本のページを StackNest から受け取って表示し、読み進めたページを StackNest に書き戻します。画像を外部ビューアで開く設定のときに効き、リモートの本も外部ビューアで開きます。ON のあいだは、ローカルコントロールが OFF でも、この Mac の中だけの受け口（127.0.0.1）が本専用のトークンだけを受け付けます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        // G60 v3: 状態の行は @State に持ち、表示時・ビューアの変更・確認の成立で計算し直す
                        // （body の中で plist を読まない。確認は設定を開いたまま成立しうる）。
                        .onAppear { refreshViewerSupportLine() }
                        .onChange(of: settings.resolvedViewerPath(for: .archive)) { _, _ in refreshViewerSupportLine() }
                        .onReceive(NotificationCenter.default.publisher(for: .confirmedViewersDidChange)) { _ in
                            refreshViewerSupportLine()
                        }
                    // G60 v3: 画像の本の外部ビューア（アーカイブの指定→既定）が対応しているか（spec §5.7）。
                    if let line = viewerSupportLine {
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    viewerReopenRows
                }

                Section("リモートキャッシュ") {
                    Text("リモート閲覧の高速化用に、ページ・表紙をディスクへ自動キャッシュします。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("上限", selection: Binding(
                        get: { RemoteCacheSettings.limitBytes() },
                        set: { v in RemoteCacheSettings.setLimitBytes(v); Task { await RemotePageCache.shared.setLimit(v); await refreshCacheUsage() } }
                    )) {
                        Text("512 MB").tag(Int64(512) * 1024 * 1024)
                        Text("1 GB").tag(Int64(1) * 1024 * 1024 * 1024)
                        Text("2 GB").tag(Int64(2) * 1024 * 1024 * 1024)
                        Text("5 GB").tag(Int64(5) * 1024 * 1024 * 1024)
                        Text("10 GB").tag(Int64(10) * 1024 * 1024 * 1024)
                        Text("無制限").tag(Int64(0))
                    }
                    Picker("保持期間", selection: Binding(
                        get: { RemoteCacheSettings.maxAgeSeconds() },
                        set: { v in RemoteCacheSettings.setMaxAgeSeconds(v); Task { await RemotePageCache.shared.setMaxAge(v) } }
                    )) {
                        Text("7 日").tag(Int64(7) * 24 * 3600)
                        Text("30 日").tag(Int64(30) * 24 * 3600)
                        Text("90 日").tag(Int64(90) * 24 * 3600)
                        Text("無効").tag(Int64(0))
                    }
                    HStack {
                        Text("使用量")
                        Spacer()
                        Text(cacheUsageText).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Toggle("開いた本を全ページ先読みする（帯域・容量を使用）", isOn: Binding(
                        get: { RemoteCacheSettings.wholeBookPrefetch() },
                        set: { RemoteCacheSettings.setWholeBookPrefetch($0) }
                    ))
                    Button("今すぐ空にする") {
                        Task { await RemotePageCache.shared.clearAll(); await refreshCacheUsage() }
                    }
                }
                .onAppear { Task { await refreshCacheUsage() } }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("表示", systemImage: "eye")
            }
            .tag(1)

            // MARK: - Tab 4: 内蔵ビューア（G54-S1: 「表示」から設定を移し、キー割り当てもここへ畳んだ。
            // リモート/オフラインでも内蔵ビューアが必ず使われるため、外部ビューア選択時もグレーアウトしない。）
            Form {
                // G57: 効き先ごとに 3 節（ビューア共通・画像ビューア・電子書籍ビューア）に分けた。
                Section("ビューア共通") {
                    ViewerCommonSettingsForm(settings: settings)
                }
                Section("画像ビューア") {
                    ImageViewerSettingsForm(settings: settings)
                }
                Section("電子書籍ビューア") {
                    EbookViewerSettingsForm(settings: settings)
                }
                Section("キー割り当て") {
                    KeyBindingsSettingsView(enabled: true, onHeightChange: { keyHeightRevision &+= 1 })
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("内蔵ビューア", systemImage: "book.closed")
            }
            .tag(3)
        }
        // 横は 600pt 完全固定（「キー」タブのキーチップ＋ボタン行が折り返さない幅）。4 タブなので
        // この幅でタブバーは折り畳まれない（5 タブ時は ">>"(Navigation Tab Bar) に collapse した・4.2f）。
        // 縦は SettingsWindowFixedSize 側でアクティブタブのフィット高さに追従させる (grow / shrink 両方向)。
        // tab: settingsTab を渡すことで、タブ切替時に updateNSView が再発火する。
        .frame(width: 600)
        .background(SettingsWindowFixedSize(
            tabBarPadding: 32,
            tab: settingsTab,
            // contentRevision: 同じタブ内で中身の高さが変わったとき updateNSView を再発火させる版数。
            //   一般タブ: ローカルコントロールのトグルでセクションが増減する。
            //   内蔵ビューアタブ（G54-S1）: キー割り当ての折りたたみ開閉で高さが変わる。
            //     G57: 電子書籍ビューアの背景を「カスタム」にすると色の行が出入りする（下位 2 ビット）。
            contentRevision: {
                switch settingsTab {
                case 0: return ServerPreferences.localAutomationEnabled() ? 1 : 0
                case 3:
                    return keyHeightRevision &* 4
                        &+ (settings.epubLightPalette == .custom ? 1 : 0)
                        &+ (settings.epubDarkPalette == .custom ? 2 : 0)
                default: return 0
                }
            }()
        ))
    }

    // MARK: - Row builders

    /// G64: 「拡張子」の行（押すとシート「拡張子と種類」を開く）。
    private var extensionsRow: some View {
        // G64 スモーク B1: 説明を行の上に置き、通常の大きさ・通常の色にする（小さい灰色の説明が読みにくかった）。
        // 見出しの列には揃えず、節のほかの行と同じ左端から始めて折り返す。
        VStack(alignment: .leading, spacing: 6) {
            Text("標準にない拡張子を足し、どの種類として扱うかを選べます。")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(String(localized: "settings.extensions.row", defaultValue: "拡張子"))
                    .frame(width: labelColumnWidth, alignment: .leading)
                Spacer(minLength: 8)
                Button("編集…") { showExtensionsSheet = true }
                    .controlSize(.small)
            }
        }
        .sheet(isPresented: $showExtensionsSheet) {
            UserExtensionsSheet(model: extensionsModel)
        }
    }

    /// 外部ビューアからの開き直しの設定。上の「StackNest と読書位置を同期する」に従うので字下げし、同期がオフなら淡色にする。
    /// 行は出し入れしない（出し入れすると窓の高さを測り直す必要がある）。
    @ViewBuilder
    private var viewerReopenRows: some View {
        let reopen = ViewerReopenSetting(settings: settings, defaults: .standard)
        Group {
            Toggle("外部ビューアからの開き直しを許可する", isOn: Binding(
                get: { settings.allowsReopenFromExternalViewer },
                set: { reopen.setAllowed($0) }))
            Text("ビューアの履歴などから、前に渡した本を開き直せるようにします。開いていて解錠済みの、この Mac のライブラリの本だけが対象です。OFF のあいだは開き直しを断りますが、ON に戻すと、OFF にする前に渡した本はまた開き直せます。")
                .font(.caption)
                .foregroundStyle(.secondary)
                // .disabled() doesn't dim text.
                .opacity(reopen.canChangeAllowed ? 1.0 : 0.5)
            Button("これまでの券を無効にする…") { confirmsTicketInvalidation = true }
                .controlSize(.small)
                .disabled(!reopen.canInvalidateTickets)
                .confirmationDialog("前に渡した本を開き直せないようにしますか？", isPresented: $confirmsTicketInvalidation,
                                    titleVisibility: .visible) {
                    Button("無効にする", role: .destructive) { reopen.invalidateTickets() }
                    Button("キャンセル", role: .cancel) {}
                        .keyboardShortcut(.defaultAction)
                } message: {
                    Text("これまでに渡した本は、StackNest から一度開き直すまで、ビューアから開き直せなくなります。")
                }
        }
        .padding(.leading, 20)
        .disabled(!reopen.canChangeAllowed)
    }

    /// G60 v3: 画像の本の外部ビューアの対応の状態を計算し直す（Info.plist と確認の記録を読む）。
    private func refreshViewerSupportLine() {
        viewerSupportLine = ExternalViewerSupportStatusText.line(
            ExternalViewerSupportStatus.make(appPath: settings.resolvedViewerPath(for: .archive), confirmed: .shared))
    }

    @ViewBuilder
    private func viewerSettingsRow(
        label: Text,
        caption: Text,
        path: String?,
        onChoose: @escaping () -> Void,
        onReset: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                label
                    .frame(width: labelColumnWidth, alignment: .leading)
                if let path {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                        .resizable()
                        .frame(width: 20, height: 20)
                    Text(FileManager.default.displayName(atPath: path))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                } else {
                    Text("(デフォルトを使用)")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let onReset {
                    Button("リセット") { onReset() }
                        .controlSize(.small)
                }
                Button("変更…") { onChoose() }
                    .controlSize(.small)
            }
            caption
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, labelColumnWidth + 8)
        }
    }

    @ViewBuilder
    private func pathSettingsRow(
        label: LocalizedStringKey,
        pathString: String,
        placeholder: LocalizedStringKey,
        onChoose: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: labelColumnWidth, alignment: .leading)
            Group {
                if pathString.isEmpty {
                    Text(placeholder)
                } else {
                    Text(pathString)
                }
            }
            .foregroundStyle(pathString.isEmpty ? .secondary : .primary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(pathString.isEmpty ? "" : pathString)
            Spacer(minLength: 8)
            Button("変更…") { onChoose() }
                .controlSize(.small)
        }
    }

    // MARK: - Actions

    private func chooseDefaultViewer() {
        if let url = runViewerPicker() {
            settings.externalViewerAppPath = url.path(percentEncoded: false)
        }
    }

    private func chooseCategoryViewer(_ category: BookCategory) {
        if let url = runViewerPicker() {
            settings.categoryViewerPaths[category] = url.path(percentEncoded: false)
        }
    }

    /// G54-S2b: EPUB 専用の外部ビューアを選ぶ。
    private func chooseEPUBViewer() {
        if let url = runViewerPicker() {
            settings.epubViewerAppPath = url.path(percentEncoded: false)
        }
    }

    private func runViewerPicker() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func chooseFixedLibrary() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType("app.shelfsmith.stacknest.library") ?? .package]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            fixedURLString = url.absoluteString
        }
    }

    /// Phase 2.5g+h+i fixup v3 micro-fix: TextField の入力を Int に変換し setter に渡す。
    /// setter が 5...100 に clamp、@Observable が thickBookThreshold の変化を thresholdInput
    /// に同期する (.onChange(of:) 経由) ので、空文字や parse 失敗時も自動で元値に戻る。
    private func commitThresholdInput() {
        if let v = Int(thresholdInput) {
            settings.thickBookThreshold = v
        }
        // 空文字 or 非数値の場合は元値を表示し直す
        thresholdInput = String(settings.thickBookThreshold)
    }

    /// Phase G3a: リモートキャッシュの現使用量を計測して表示テキストを更新。
    private func refreshCacheUsage() async {
        let bytes = await RemotePageCache.shared.totalBytes()
        let mb = Double(bytes) / (1024 * 1024)
        cacheUsageText = mb >= 1024 ? String(format: "%.2f GB", mb / 1024) : String(format: "%.0f MB", mb)
    }

}

/// 設定 window のサイズを AppKit の resize event 直 hook で制御する。
///
/// 達成: 横 460pt 完全固定 + 縦はアクティブタブの scrollbar が出ない高さに追従 (grow/shrink) +
/// 最小まで縮小可。
///
/// v11 までは `window.minSize/maxSize` で範囲指定したが、SwiftUI scene の
/// `.windowResizability(...)` が我々の設定を override して resize 復活する事象が観測された
/// (smoke v11 で「また任意にリサイズ出来る状態に戻った」)。よって `NSWindowDelegate` の
/// `windowWillResize(_:to:)` を直接 hook して **resize event 中にリアルタイム clamp** に切り替える。
/// この event は AppKit が必ず呼ぶ最終的な resize 決定点で、scene 側の override も上書きされない。
///
/// SwiftUI が既に NSWindow.delegate を設定済の可能性があるため、proxy 構造で:
///   - `windowWillResize` だけ自前で override (横は 460 / 縦は [min, max] に clamp)
///   - その他の delegate method は `forwardingTarget` で SwiftUI 側 delegate に転送
/// これで SwiftUI scene の close/minimize 等の handling は壊さない。
///
/// TabView 対応 (Phase 2.6b-2-4 fixup): NSTabView は active page のみ mount するため、
/// documentHeight は **現在表示中タブ** の真サイズになる。よって `tab` を stored property に
/// 持ち、タブ切替で updateNSView を再発火させ、window をアクティブタブの fitted 高さへ
/// **grow / shrink 両方向** で snap する (最初のタブ高さに固定すると、より高いタブで clip し
/// scrollbar が出る / より低いタブで余白が出る)。
struct SettingsWindowFixedSize: NSViewRepresentable {
    private let fixedWidth: CGFloat = 600
    private let minHeight: CGFloat = 240
    /// documentView.frame.height に加える余裕。
    /// 24pt では smoke v13 でわずかに scrollbar が残ったため 48pt に増量。
    /// Form (.grouped) の最終 row 下端余白や section gap が documentView frame に
    /// 含まれない分のバッファ。TabView の tab bar 分 (macOS で ~28-34pt) を tabBarPadding で加算。
    private let heightPadding: CGFloat
    private let tabBarPadding: CGFloat
    /// G54-S1: 窓の高さの上限を「その画面で使える高さ」の何割にするか。
    /// 画面いっぱいに広がると圧迫感があるので余裕を残す（作者の判断で 0.85）。
    private let maxHeightScreenFraction: CGFloat = 0.85
    /// 現在のタブ index。値が変わると SwiftUI が updateNSView を再呼び出しし、
    /// アクティブタブの高さへ追従できる (この struct が値を読まなくても、
    /// stored property の変化が再描画トリガになる)。
    let tab: Int
    /// タブ内コンテンツの動的増減を表す版数。値が変わると updateNSView が再発火し、
    /// 同一タブ内でセクションが増減した場合（共有タブのサーバ ON/OFF）でも高さが追従する。
    let contentRevision: Int

    init(tabBarPadding: CGFloat = 0, tab: Int = 0, contentRevision: Int = 0) {
        self.tabBarPadding = tabBarPadding
        self.heightPadding = 48 + tabBarPadding
        self.tab = tab
        self.contentRevision = contentRevision
    }

    func makeCoordinator() -> ResizeDelegate {
        ResizeDelegate(fixedWidth: fixedWidth, minHeight: minHeight)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { apply(to: view.window, delegate: context.coordinator) }
        // G54-S1: 使える高さは画面ごとに違うので、画面が変わったら測り直す。
        // ・didChangeScreenNotification: 窓を別の画面へ動かした
        // ・didChangeScreenParametersNotification: 解像度変更・ディスプレイの抜き差し・Dock の表示切替
        context.coordinator.observeScreenChanges { [self, weak view, weak coordinator = context.coordinator] changedWindowID in
            guard let view, let coordinator else { return }
            // didChangeScreenNotification（changedWindowID != nil）が別窓宛てのときは無視する。
            // これが無いと、他の窓が画面をまたいだだけで settings 窓の高さが測り直され、
            // ユーザーが手で広げた高さが fitted 高さへ巻き戻ってしまう。
            // didChangeScreenParametersNotification（changedWindowID == nil）は全体変化なので常に通す。
            if let changedWindowID, changedWindowID != view.window.map(ObjectIdentifier.init) {
                return
            }
            apply(to: view.window, delegate: coordinator)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { apply(to: nsView.window, delegate: context.coordinator) }
        // 共有タブのサーバ ON/OFF など同一タブ内の動的増減では、updateNSView 発火時点で
        // Form のレイアウトパス（セクション追加）がまだ終わっておらず documentView.frame.height が
        // 旧値のことがある。1 runloop 後にもう一度計測して確実に追従させる。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            apply(to: nsView.window, delegate: context.coordinator)
        }
        // G54-S1: 上の 2 回は 一般 タブの非アニメーションなセクション増減向けにチューニングされている。
        // 内蔵ビューアタブの DisclosureGroup はアニメーションして開閉するため、+0.05s 時点でも
        // documentView の高さがまだ遷移途中で、開くと中間の高さでスナップし、閉じても高いまま残る
        // ことがあった。アニメーション完了後にもう一度測り直す。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            apply(to: nsView.window, delegate: context.coordinator)
        }
    }

    private func apply(to window: NSWindow?, delegate: ResizeDelegate) {
        guard let window else { return }
        window.setFrameAutosaveName("")
        window.styleMask.insert(.resizable)

        // SwiftUI 側が設定した delegate を proxy 経由で残しつつ、windowWillResize は自前で奪う。
        if window.delegate !== delegate {
            delegate.proxyTarget = window.delegate
            window.delegate = delegate
        }

        guard let contentView = window.contentView else { return }

        // Form (.grouped) は内部に NSScrollView を持ち、その documentView の frame.height が
        // **scroll content の真サイズ** (= 全項目を表示しきる高さ)。これを使わないと、
        // fittingSize は ScrollView viewport size (現 window 高さ依存) を返し、循環参照で
        // max が現高さに張り付いて全項目を表示できなかった (smoke v12 で観測)。
        // 内蔵ビューアタブ（G54-S1）専用の ScrollView（maxHeight:.infinity で充填）は撤去済みで、
        // 今は他タブ同様 Form (.grouped) の NSScrollView の documentView 全高で測る。
        // これで全行が収まる高さに window が伸び、スクロール不要になる（画面より高い場合のみ内部スクロール）。
        let documentHeight = Self.findScrollViewDocumentHeight(in: contentView)
        let baseHeight = documentHeight ?? contentView.fittingSize.height
        guard baseHeight > 0 else { return }

        // アクティブタブの fitted 高さ。tab bar 分も含めた全項目を表示しきる高さ。
        // G54-S1: 画面基準の上限で clamp する。従来はコメントで「画面より高い場合のみ内部スクロール」と
        // 書きながら実際には上限が無く、行数の多いタブ（キー割り当て）で窓が画面を超えうる状態だった。
        // NSScreen.visibleFrame はメニューバーと Dock を除いた「実際に窓を置ける領域」なので、
        // Dock の表示状態や外部ディスプレイの違いがそのまま反映される。
        let wanted = baseHeight + heightPadding
        let fittedHeight = Self.clampToScreen(wanted, window: window, fraction: maxHeightScreenFraction, minHeight: minHeight)
        delegate.maxHeight = fittedHeight

        // window.minSize/maxSize も併用 (scene が override する前提だが保険として残す)。
        // G54-S1 Codex 指摘: `minSize`/`maxSize` は **frame 座標**（タイトルバー込み）の制約だが、
        // `minHeight`/`fittedHeight` は content 高さ。そのまま入れると
        // `setContentSize(height: fittedHeight)` が要求する frame（= fittedHeight + chrome）が
        // maxSize に引き戻され、viewport が chrome 1 本分低くなって余計なスクロールが出る。
        // 同じ chrome を足して frame 座標へ揃える（`clampToScreen` が画面上限から chrome を
        // 引いているので、足し戻しても frame は画面の `maxHeightScreenFraction` に収まる）。
        let chrome = Self.chromeHeight(of: window)
        let limits = Self.frameSizeLimits(contentMin: minHeight, contentMax: fittedHeight, width: fixedWidth, chrome: chrome)
        window.minSize = limits.min
        window.maxSize = limits.max

        // 横ズレ、または現高さがアクティブタブの fitted 高さと ~1pt 超ズレている場合に snap。
        // TabView では active page のみ mount するため、タブ切替ごとに fittedHeight が変わる。
        // grow (より高いタブへ) / shrink (より低いタブへ) **両方向** で追従させ、
        // clip も余白も出さない。
        let needsSnap = abs(window.frame.width - fixedWidth) > 1
            || abs(contentView.frame.height - fittedHeight) > 1
        if needsSnap {
            window.setContentSize(NSSize(width: fixedWidth, height: fittedHeight))
        }
    }

    /// 窓が載っている画面で使える高さの `fraction` 倍を上限として、コンテンツ高さを丸める。
    /// 画面が特定できないとき（`window.screen` も `NSScreen.main` も nil）は上限なしで返す。
    /// 同様に、算出した上限 (`limit`) が 0 以下（タイトルバー等の chrome が画面高さを超える等の異常値）の
    /// ときも上限なしで `wanted` をそのまま返す。
    /// `setContentSize` はコンテンツ高さを取るので、窓全体との差（タイトルバー等）を引いてから比べる。
    /// `minHeight` 未満の画面（目安 ~310pt 以下）では `limit` が `minHeight` を割り込みうるため、
    /// 上限が下限を下回らないよう `max(minHeight, limit)` で底上げしてから `wanted` と比べる
    /// （呼び出し側が `window.maxSize < window.minSize` を設定してしまうのを防ぐ）。
    static func clampToScreen(_ wanted: CGFloat, window: NSWindow, fraction: CGFloat, minHeight: CGFloat) -> CGFloat {
        guard let screen = window.screen ?? NSScreen.main else { return wanted }
        let chrome = chromeHeight(of: window)
        let limit = screen.visibleFrame.height * fraction - chrome
        guard limit > 0 else { return wanted }
        return min(wanted, max(minHeight, limit))
    }

    /// 窓の frame 高さと content 高さの差（タイトルバー等）。
    /// `setContentSize` が動かすのは `contentView` なので、変換の基準も `contentView` の高さに揃える
    /// （フルサイズ content view を使わない通常の窓では `contentLayoutRect.height` と一致する）。
    static func chromeHeight(of window: NSWindow) -> CGFloat {
        let contentHeight = window.contentView?.frame.height ?? window.frame.height
        return max(0, window.frame.height - contentHeight)
    }

    /// content 高さの下限・上限を `NSWindow.minSize` / `maxSize` が要求する frame 座標へ写す。
    /// 上限が下限を下回らないよう（AppKit が未定義の挙動になる）下限で底上げする。
    static func frameSizeLimits(contentMin: CGFloat, contentMax: CGFloat, width: CGFloat, chrome: CGFloat)
        -> (min: NSSize, max: NSSize) {
        let minFrameHeight = contentMin + chrome
        let maxFrameHeight = max(minFrameHeight, contentMax + chrome)
        return (NSSize(width: width, height: minFrameHeight), NSSize(width: width, height: maxFrameHeight))
    }

    /// SwiftUI Form (.grouped) は内部に NSScrollView を持つので、再帰的に探して
    /// documentView の真サイズを取得する。NSHostingView / NSStackView 等を経由しても辿れるよう
    /// 全 subview 再帰で探索。
    private static func findScrollViewDocumentHeight(in view: NSView) -> CGFloat? {
        if let scrollView = view as? NSScrollView, let document = scrollView.documentView {
            return document.frame.height
        }
        for sub in view.subviews {
            if let height = findScrollViewDocumentHeight(in: sub) {
                return height
            }
        }
        return nil
    }

    /// SwiftUI が設定した delegate を proxy しつつ、`windowWillResize` だけは自前で clamp。
    final class ResizeDelegate: NSObject, NSWindowDelegate {
        let fixedWidth: CGFloat
        let minHeight: CGFloat
        var maxHeight: CGFloat = 600
        weak var proxyTarget: NSWindowDelegate?

        /// G54-S1: 画面が変わったときに高さを測り直すための購読。二重購読しない。
        private var screenObservers: [NSObjectProtocol] = []

        init(fixedWidth: CGFloat, minHeight: CGFloat) {
            self.fixedWidth = fixedWidth
            self.minHeight = minHeight
        }

        // G54-S1 実装時の適応: brief 記載の `DispatchQueue.main.async { onChange() }` は Swift 6 の厳格な
        // 並行性検査で "sending 'onChange' risks causing data races" になり不可（makeNSView 側で作られる
        // onChange は @MainActor isolated closure なので、@Sendable な NotificationCenter コールバックへ
        // 素通しできない）。`onChange` を `@MainActor` と明示し、`Task { @MainActor in }` で
        // isolation を保ったままホップする（実行内容・タイミングは同じ: 常に main で呼ばれる）。
        //
        // `onChange` 内で参照 (view, coordinator) を weak に落とすのは呼び出し側 (makeNSView) の責務。
        // `NotificationCenter` は `addObserver(forName:...)` に渡したブロックを**登録が生きている間
        // ずっと強参照**する（`screenObservers` に積むトークンとは独立）。もし `onChange` が
        // コーディネータ (= このメソッドの self) を強参照していると、
        // NotificationCenter（プロセス寿命） → block → onChange → self という経路ができ、
        // self の refcount が 0 にならず `deinit` が永久に呼ばれない。`deinit` が呼ばれなければ
        // `removeObserver` にも到達できず、コーディネータと NSView が両方リークしたまま
        // 孤児化した observer が以後の画面変化ごとに発火し続ける。
        // G54-S1: didChangeScreenNotification は object にどの窓の画面が変わったかを積む
        // （didChangeScreenParametersNotification は全体変化なので object を持たない）。
        // 呼び出し側で「自分の窓宛てか」を判定できるよう、object をそのまま渡すのではなく
        // `ObjectIdentifier` に写像してから `onChange` へ渡す。NSWindow 自体を Task 境界越しに
        // 送るのは上のコメントの理由（`@Sendable` でない）でできないが、`ObjectIdentifier` は
        // Sendable な値型なので同じ Task 越しのホップに乗せられる。nil は
        // didChangeScreenParametersNotification（全体変化・常に通す）を表す。
        func observeScreenChanges(onChange: @escaping @MainActor (ObjectIdentifier?) -> Void) {
            guard screenObservers.isEmpty else { return }
            let center = NotificationCenter.default
            screenObservers = [
                center.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { note in
                    let changedWindowID = (note.object as AnyObject?).map(ObjectIdentifier.init)
                    Task { @MainActor in onChange(changedWindowID) }
                },
                center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
                    Task { @MainActor in onChange(nil) }
                },
            ]
        }

        deinit {
            for o in screenObservers { NotificationCenter.default.removeObserver(o) }
        }

        // 自前で実装している method はここで処理、それ以外は forwardingTarget に転送する。
        func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
            // frameSize は window frame size (titlebar 込み)。content height = frame.height - titlebar。
            let safeTitleBar = SettingsWindowFixedSize.chromeHeight(of: sender)
            let proposedContentHeight = frameSize.height - safeTitleBar
            let clampedContentHeight = min(max(proposedContentHeight, minHeight), maxHeight)
            return NSSize(width: fixedWidth, height: clampedContentHeight + safeTitleBar)
        }

        // proxyTarget が実装している method を responds(to:) / forwardingTarget(for:) で転送。
        override func responds(to aSelector: Selector!) -> Bool {
            if super.responds(to: aSelector) { return true }
            return proxyTarget?.responds(to: aSelector) ?? false
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            return proxyTarget
        }
    }
}
