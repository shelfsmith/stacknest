// SPDX-License-Identifier: MIT
import Combine
import Foundation
import Sparkle

/// G69: 自動アップデートの係。Sparkle の標準の更新（`SPUStandardUpdaterController`）を 1 つ持つ。
///
/// - 配信元は Info.plist の `SUFeedURL` に固定する。Sparkle は defaults に書かれた `SUFeedURL` を
///   Info.plist より優先する（古い API の名残）ので、作るたびに defaults の値を消し、デリゲートの
///   `feedURLString(for:)` からも Info.plist の値を返す。
/// - 更新の確認で Mac の情報を送らない（spec の反目標）。Sparkle は `SUSendProfileInfo` も defaults を
///   Info.plist より優先して読むので、`SUFeedURL` と一緒に defaults の値を消す。起動の後に defaults へ
///   書かれても送らないように、デリゲートの `allowedSystemProfileKeys(for:)` は空の配列を返す。
/// - フィードは HTTPS だけを受け付ける。`feedURLString(for:)` が nil を返しても Sparkle は Info.plist の値へ
///   戻って確認してしまうので、HTTPS でないときは `updater(_:mayPerform:)` で確認そのものを断る。
/// - メニュー（「アップデートを確認…」）と設定（自動で確認するか・最後に確認した日時）は、この係の
///   `canCheckForUpdates`・`automaticallyChecksForUpdates`・`lastUpdateCheckDate`・`checkForUpdates()` を使う。
///
/// 試験は `startingUpdater: false` で作り、本物の確認を走らせない。`shared` は起動時
/// （`applicationDidFinishLaunching`）とメニュー・設定が参照するが、App のユニットテストのホストでは
/// Sparkle を起動しない（`startsUpdaterAtLaunch`）。
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    /// アプリで 1 つの係。最初に参照した時に作られ、Sparkle を起動する（テストホストでは起動しない）。
    /// 守りをここに置くのは、起動時の呼び出しより先にメニューや設定の画面が `shared` を参照しうるため。
    static let shared = AppUpdater(startingUpdater: startsUpdaterAtLaunch)

    /// `shared` が Sparkle を起動するか。App のユニットテストのホスト（本物の StackNest.app が起動する）では
    /// 起動しない。起動すると作者の実物の defaults で更新の確認を予定し、ネットワークへ出たり画面を出したりしうる。
    nonisolated static var startsUpdaterAtLaunch: Bool { !AppEnvironment.isRunningUnitTests }

    /// Info.plist より defaults を優先して Sparkle が読むため、起動時に defaults から消すキー。
    /// `SUFeedURL`（配信元）と `SUSendProfileInfo`（Mac の情報を送るか）。
    static let userDefaultsOverrideKeys = ["SUFeedURL", "SUSendProfileInfo"]

    /// いま「アップデートを確認…」を押せるか（Sparkle の `canCheckForUpdates` の写し）。
    @Published private(set) var canCheckForUpdates = false

    /// 最後に確認した日時（Sparkle の `lastUpdateCheckDate` の写し。まだ一度も確認していなければ nil）。
    /// 確認が終わると Sparkle が KVO で知らせるので、設定の画面がそのまま新しい日時に変わる。
    @Published private(set) var lastUpdateCheckDate: Date?

    /// Info.plist の `SUFeedURL` が HTTPS のときだけその文字列、それ以外は nil。
    /// 不変の `String?` なので、Sparkle がどのスレッドから呼んでも `nonisolated` のデリゲートから安全に読める。
    private let trustedFeedURLString: String?

    private var controller: SPUStandardUpdaterController!
    private var subscriptions: Set<AnyCancellable> = []

    /// 中の Sparkle の updater（試験と、この係の中だけで使う）。
    var sparkleUpdater: SPUUpdater { controller.updater }

    /// - Parameters:
    ///   - startingUpdater: Sparkle を起動するか（試験は false）。
    ///   - defaults: 起動時に `SUFeedURL`・`SUSendProfileInfo` を消す defaults。
    ///   - bundle: `SUFeedURL` を読む bundle（ふつうは app 自身）。
    convenience init(startingUpdater: Bool = true, defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.init(startingUpdater: startingUpdater, defaults: defaults, infoDictionary: bundle.infoDictionary ?? [:])
    }

    /// Info.plist の辞書を直に渡す形（試験で `http://` などの値を差し込むための継ぎ目）。
    init(startingUpdater: Bool, defaults: UserDefaults, infoDictionary: [String: Any]) {
        trustedFeedURLString = Self.httpsFeedURLString(infoDictionary["SUFeedURL"])
        // Sparkle が起動して feed を読む前に、defaults に書かれた配信元と「Mac の情報を送る」を消す。
        Self.clearUserDefaultsOverrides(defaults)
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
        controller.updater.publisher(for: \.lastUpdateCheckDate, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    guard let self, self.lastUpdateCheckDate != value else { return }
                    self.lastUpdateCheckDate = value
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

    /// メニューの「アップデートを確認…」。Sparkle の標準の画面で確認する。
    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    /// defaults に書かれた `SUFeedURL`・`SUSendProfileInfo` を消す（別の配信元へ向けられないように、
    /// Mac の情報を送らないように。起動時に呼ぶ）。
    static func clearUserDefaultsOverrides(_ defaults: UserDefaults) {
        for key in userDefaultsOverrideKeys {
            defaults.removeObject(forKey: key)
        }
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

    /// Mac の情報（system profile）は 1 つも送らない。nil は「既定（すべて）」なので空の配列を返す。
    /// `SUSendProfileInfo` が後から defaults に書かれても、feed の URL に何も付かない。
    nonisolated func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? {
        []
    }

    /// Info.plist の配信元が HTTPS でなければ確認させない。
    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard trustedFeedURLString == nil else { return }
        throw NSError(domain: "app.shelfsmith.stacknest.AppUpdater", code: 1, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "アップデートの配信元の設定が正しくないため、アップデートを確認できません。"),
        ])
    }
}
