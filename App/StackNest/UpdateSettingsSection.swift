// SPDX-License-Identifier: MIT
import SwiftUI

/// G69: 設定の節「アップデート」が使う係の形。本物は `AppUpdater`、試験は偽物を注入する
/// （本物は Sparkle を通して実物の defaults に書くため）。
@MainActor
protocol UpdateSettingsModel: ObservableObject {
    /// 自動でアップデートを確認するか。
    var automaticallyChecksForUpdates: Bool { get set }
    /// 最後に確認した日時（まだ一度も確認していなければ nil）。
    var lastUpdateCheckDate: Date? { get }
}

extension AppUpdater: UpdateSettingsModel {}

/// G69: 節「アップデート」に出す文字列。
enum UpdateSettingsText {
    /// 最後に確認した日時の表示。一度も確認していなければ「まだ確認していません」。
    static func lastCheck(_ date: Date?) -> String {
        guard let date else { return String(localized: "まだ確認していません") }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// G69: 設定 ▸ 一般 ▸ 節「アップデート」。自動で確認するかのトグル・最後に確認した日時・通信の説明。
struct UpdateSettingsSection<Model: UpdateSettingsModel>: View {
    @ObservedObject var updater: Model

    init(updater: Model) {
        self.updater = updater
    }

    /// トグルの Binding。係の `automaticallyChecksForUpdates` を読み書きする（Sparkle が保存する）。
    var automaticChecks: Binding<Bool> {
        let updater = updater
        return Binding(
            get: { updater.automaticallyChecksForUpdates },
            set: { updater.automaticallyChecksForUpdates = $0 })
    }

    var body: some View {
        Section("アップデート") {
            Toggle("アップデートを自動で確認する", isOn: automaticChecks)
            LabeledContent("最後に確認した日時") {
                Text(UpdateSettingsText.lastCheck(updater.lastUpdateCheckDate))
                    .foregroundStyle(.secondary)
            }
            Text("更新の確認では GitHub に接続します。Mac の情報は送りません。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension UpdateSettingsSection where Model == AppUpdater {
    /// アプリの係（`AppUpdater.shared`）を使う形。
    init() {
        self.init(updater: AppUpdater.shared)
    }
}

/// G69: メニューの「アップデートを確認…」。`AppUpdater` を観察し、Sparkle が確認できないとき（確認中など）は押せない。
/// `App` の本体で `.disabled(!AppUpdater.shared.canCheckForUpdates)` と書くと SwiftUI が変化を追わないので、
/// 観察する小さな View に包む。
struct CheckForUpdatesButton: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        Button("アップデートを確認…") {
            updater.checkForUpdates()
        }
        .disabled(!updater.canCheckForUpdates)
    }
}
