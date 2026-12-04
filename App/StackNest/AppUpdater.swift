// SPDX-License-Identifier: MIT
import Combine
import Foundation
import Sparkle

/// G69: 自動アップデートの係。Sparkle の標準の更新（`SPUStandardUpdaterController`）を 1 つ持つ。
///
/// - 配信元は Info.plist の `SUFeedURL` に固定する。Sparkle は defaults に書かれた `SUFeedURL` を
///   Info.plist より優先する（古い API の名残）ので、作るたびに defaults の値を消し、デリゲートの
///   `feedURLString(for:)` からも Info.plist の値を返す。
/// - フィードは HTTPS だけを受け付ける。`feedURLString(for:)` が nil を返しても Sparkle は Info.plist の値へ
///   戻って確認してしまうので、HTTPS でないときは `updater(_:mayPerform:)` で確認そのものを断る。
/// - メニュー（「アップデートを確認…」）と設定（自動で確認するか・最後に確認した日時）は、この係の
///   `canCheckForUpdates`・`automaticallyChecksForUpdates`・`lastUpdateCheckDate`・`checkForUpdates()` を使う。
///
/// 試験は `startingUpdater: false` で作り、本物の確認を走らせない（`shared` には触らない）。
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    /// アプリで 1 つの係。最初に参照した時に作られ、Sparkle を起動する。
    static let shared = AppUpdater()

    /// いま「アップデートを確認…」を押せるか（Sparkle の `canCheckForUpdates` の写し）。
    @Published private(set) var canCheckForUpdates = false

    /// Info.plist の `SUFeedURL` が HTTPS のときだけその文字列、それ以外は nil。
    /// 不変の `String?` なので、Sparkle がどのスレッドから呼んでも `nonisolated` のデリゲートから安全に読める。
    private let trustedFeedURLString: String?

    private var controller: SPUStandardUpdaterController!
    private var subscriptions: Set<AnyCancellable> = []

    /// 中の Sparkle の updater（試験と、この係の中だけで使う）。
    var sparkleUpdater: SPUUpdater { controller.updater }

    /// - Parameters:
    ///   - startingUpdater: Sparkle を起動するか（試験は false）。
    ///   - defaults: 起動時に `SUFeedURL` を消す defaults。
    ///   - bundle: `SUFeedURL` を読む bundle（ふつうは app 自身）。
    convenience init(startingUpdater: Bool = true, defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.init(startingUpdater: startingUpdater, defaults: defaults, infoDictionary: bundle.infoDictionary ?? [:])
    }

    /// Info.plist の辞書を直に渡す形（試験で `http://` などの値を差し込むための継ぎ目）。
    init(startingUpdater: Bool, defaults: UserDefaults, infoDictionary: [String: Any]) {
        trustedFeedURLString = Self.httpsFeedURLString(infoDictionary["SUFeedURL"])
        // Sparkle が起動して feed を読む前に、defaults に書かれた配信元を消す。
        Self.clearUserDefaultsFeedURL(defaults)
        super.init()
        controller = SPUStandardUpdaterController(
            startingUpdater: startingUpdater, updaterDelegate: self, userDriverDelegate: nil)

        // KVO の知らせは値を書き換えたスレッドで届く。Sparkle はメインでしか書き換えないが、念のためメインへ回す。
        controller.updater.publisher(for: \.canCheckForUpdates, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    guard let self, self.canCheckForUpdates != value else { return }
                    self.canCheckForUpdates = value
                }
            }
            .store(in: &subscriptions)
    }

    /// 自動でアップデートを確認するか（Sparkle の値そのもの。Sparkle が保存する）。
    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set {
            guard controller.updater.automaticallyChecksForUpdates != newValue else { return }
            objectWillChange.send()
            controller.updater.automaticallyChecksForUpdates = newValue
        }
    }

    /// 最後に確認した日時（まだ一度も確認していなければ nil）。
    var lastUpdateCheckDate: Date? { controller.updater.lastUpdateCheckDate }

    /// メニューの「アップデートを確認…」。Sparkle の標準の画面で確認する。
    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    /// defaults に書かれた `SUFeedURL` を消す（別の配信元へ向けられないように。起動時に呼ぶ）。
    static func clearUserDefaultsFeedURL(_ defaults: UserDefaults) {
        defaults.removeObject(forKey: "SUFeedURL")
    }

    /// 値が `https://<host>…` の文字列のときだけ返す。
    nonisolated private static func httpsFeedURLString(_ value: Any?) -> String? {
        guard let string = value as? String,
              let components = URLComponents(string: string),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return string
    }

    // MARK: - SPUUpdaterDelegate

    /// 配信元は Info.plist の値に固定する。HTTPS でなければ nil（確認は下の `mayPerform` で断る）。
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        trustedFeedURLString
    }

    /// Info.plist の配信元が HTTPS でなければ確認させない。
    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard trustedFeedURLString == nil else { return }
        throw NSError(domain: "app.shelfsmith.stacknest.AppUpdater", code: 1, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "アップデートの配信元の設定が正しくないため、アップデートを確認できません。"),
        ])
    }
}
