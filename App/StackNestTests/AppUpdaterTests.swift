// SPDX-License-Identifier: MIT
import Foundation
import Sparkle
import Testing
@testable import StackNest

/// G69: 更新の係 `AppUpdater` の試験。
///
/// どの試験も `startingUpdater: false` で作り、本物の更新の確認を走らせない（`AppUpdater.shared` には触らない）。
/// defaults を使う試験は使い捨ての `UserDefaults(suiteName:)` を使い、終わりに消す。
@MainActor
@Suite(.serialized) struct AppUpdaterTests {
    private static let appFeedURL = "https://github.com/shelfsmith/stacknest/releases/latest/download/appcast.xml"

    /// 使い捨ての defaults を作り、本体を走らせてから消す。
    private func withScratchDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "AppUpdaterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func feedURLIgnoresUserDefaults() throws {
        try withScratchDefaults { defaults in
            defaults.set("https://evil.example/appcast.xml", forKey: "SUFeedURL")
            AppUpdater.clearUserDefaultsOverrides(defaults)
            #expect(defaults.object(forKey: "SUFeedURL") == nil)

            defaults.set("https://evil.example/appcast.xml", forKey: "SUFeedURL")
            let updater = AppUpdater(
                startingUpdater: false, defaults: defaults, bundle: Bundle(for: StackNestAppDelegate.self))
            // init も起動時の掃除として defaults の値を消す。
            #expect(defaults.object(forKey: "SUFeedURL") == nil)
            #expect(updater.feedURLString(for: updater.sparkleUpdater) == Self.appFeedURL)
            #expect(throws: Never.self) { try updater.updater(updater.sparkleUpdater, mayPerform: .updates) }
        }
    }

    @Test func feedURLRejectsNonHTTPS() throws {
        try withScratchDefaults { defaults in
            let updater = AppUpdater(
                startingUpdater: false, defaults: defaults,
                infoDictionary: ["SUFeedURL": "http://github.com/shelfsmith/stacknest/releases/latest/download/appcast.xml"])
            #expect(updater.feedURLString(for: updater.sparkleUpdater) == nil)
        }
    }

    /// nil を返すだけでは Sparkle は Info.plist の値へ戻って確認してしまうので、確認そのものを断る。
    @Test func refusesUpdateCheckWithoutHTTPSFeed() throws {
        try withScratchDefaults { defaults in
            for info: [String: Any] in [
                ["SUFeedURL": "http://github.com/shelfsmith/stacknest/releases/latest/download/appcast.xml"],
                ["SUFeedURL": "https://"],
                [:],
            ] {
                let updater = AppUpdater(startingUpdater: false, defaults: defaults, infoDictionary: info)
                #expect(throws: (any Error).self) {
                    try updater.updater(updater.sparkleUpdater, mayPerform: .updatesInBackground)
                }
            }
        }
    }

    @Test func togglesAutomaticChecks() throws {
        // Sparkle はこの値をホストの app（試験では StackNest.app そのもの）の標準の defaults に書く。
        // 作者の実物の設定を変えたまま残さないよう、元の値に戻す。
        let key = "SUEnableAutomaticChecks"
        let standard = UserDefaults.standard
        let previous = standard.object(forKey: key)
        defer {
            if let previous { standard.set(previous, forKey: key) } else { standard.removeObject(forKey: key) }
        }
        try withScratchDefaults { defaults in
            let updater = AppUpdater(
                startingUpdater: false, defaults: defaults, bundle: Bundle(for: StackNestAppDelegate.self))
            updater.automaticallyChecksForUpdates = false
            #expect(updater.sparkleUpdater.automaticallyChecksForUpdates == false)
            #expect(updater.automaticallyChecksForUpdates == false)
            updater.automaticallyChecksForUpdates = true
            #expect(updater.sparkleUpdater.automaticallyChecksForUpdates == true)
        }
    }

    /// 「Mac の情報は送らない」（spec の反目標）。Sparkle は `SUSendProfileInfo` を defaults → Info.plist の順に読むので、
    /// defaults に書かれた値を起動時に消す（配信元の `SUFeedURL` と同じ扱い）。
    @Test func clearsSystemProfileOverride() throws {
        try withScratchDefaults { defaults in
            defaults.set(true, forKey: "SUSendProfileInfo")
            defaults.set("https://evil.example/appcast.xml", forKey: "SUFeedURL")
            defaults.set("keep", forKey: "SomethingElse")
            AppUpdater.clearUserDefaultsOverrides(defaults)
            #expect(defaults.object(forKey: "SUSendProfileInfo") == nil)
            #expect(defaults.object(forKey: "SUFeedURL") == nil)
            #expect(defaults.string(forKey: "SomethingElse") == "keep")

            defaults.set(true, forKey: "SUSendProfileInfo")
            _ = AppUpdater(startingUpdater: false, defaults: defaults, bundle: Bundle(for: StackNestAppDelegate.self))
            // init も起動時の掃除として消す。
            #expect(defaults.object(forKey: "SUSendProfileInfo") == nil)
        }
    }

    /// defaults に `SUSendProfileInfo` を後から書かれても（起動時の掃除の後でも）Mac の情報は 1 つも送らない。
    /// デリゲートの許すキーは空で、Sparkle が feed の URL に付ける情報（`systemProfileArray`）も空になる。
    @Test func allowsNoSystemProfileKeys() throws {
        try withScratchDefaults { defaults in
            let updater = AppUpdater(
                startingUpdater: false, defaults: defaults, bundle: Bundle(for: StackNestAppDelegate.self))
            // Through the protocol: a near-miss signature would compile as an unrelated method and return nil here.
            let delegate: any SPUUpdaterDelegate = updater
            #expect(delegate.allowedSystemProfileKeys?(for: updater.sparkleUpdater) == [])
            #expect(updater.sparkleUpdater.systemProfileArray.isEmpty)
        }
    }

    /// 起動していないことは Sparkle 自身の値で見る。`startUpdater` は成功すると同期で `canCheckForUpdates` を
    /// true にする（写しの `canCheckForUpdates` はメインへ回してから届くので、ここでは証拠にならない）。
    @Test func doesNotStartWhenAskedNotTo() throws {
        try withScratchDefaults { defaults in
            let updater = AppUpdater(
                startingUpdater: false, defaults: defaults, bundle: Bundle(for: StackNestAppDelegate.self))
            #expect(updater.sparkleUpdater.canCheckForUpdates == false)
            #expect(updater.sparkleUpdater.sessionInProgress == false)
        }
    }

    /// 写し（`@Published`）はメインのキューを経て届く。キューを掃いてから読むと Sparkle の値に揃っている。
    /// 最後に確認した日時は Sparkle がホストの app（試験では StackNest.app）の標準の defaults の
    /// `SULastCheckTime` から読むので、決まった日時を入れておき、終わりに元へ戻す。
    @Test func mirrorsLastUpdateCheckDateAfterDrainingMainQueue() async throws {
        let key = "SULastCheckTime"
        let standard = UserDefaults.standard
        let previous = standard.object(forKey: key)
        defer {
            if let previous { standard.set(previous, forKey: key) } else { standard.removeObject(forKey: key) }
        }
        let seeded = Date(timeIntervalSince1970: 1_800_000_000)
        standard.set(seeded, forKey: key)

        let name = "AppUpdaterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let updater = AppUpdater(
            startingUpdater: false, defaults: defaults, bundle: Bundle(for: StackNestAppDelegate.self))
        // まだ届いていない（受け取りはメインのキューの次の回）。
        #expect(updater.lastUpdateCheckDate == nil)

        await Self.drainMainQueue()
        #expect(updater.lastUpdateCheckDate == seeded)
        #expect(updater.lastUpdateCheckDate == updater.sparkleUpdater.lastUpdateCheckDate)
        #expect(updater.canCheckForUpdates == updater.sparkleUpdater.canCheckForUpdates)
    }

    /// メインのキューに 1 つ積み、それが走るまで待つ（先に積まれた写しの受け取りが先に走る）。
    private static func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// G69: 起動時に作る `AppUpdater.shared` は、App のユニットテストのホストでは Sparkle を起動しない。
///
/// 試験はホストとして本物の StackNest.app を起動するので、起動の処理（`applicationDidFinishLaunching`・
/// メニュー）も走る。ここで Sparkle が起動すると、作者の実物の defaults を読んで更新の確認を予定し、
/// ネットワークへ出たり、確認の画面を出して試験を止めたりしうる。判定は既存の
/// `AppEnvironment.isRunningUnitTests` を使い、守りは `shared` を作るところに置く（メニューや設定の
/// 画面が先に `shared` を参照しても起動しないように）。
@MainActor
@Suite("Sparkle はテストホストで起動しない（G69）")
struct AppUpdaterTestHostGuardTests {
    @Test("テストホストでは shared が Sparkle を起動していない")
    func sharedIsNotStartedInTestHost() {
        // 前提: テストホストとして走っている（判定そのものが壊れたら気づけるように）。
        #expect(AppEnvironment.isRunningUnitTests)
        #expect(AppUpdater.startsUpdaterAtLaunch == false)
        // 本題: 起動していれば `startUpdater` が同期で true にする値。
        #expect(AppUpdater.shared.sparkleUpdater.canCheckForUpdates == false)
        #expect(AppUpdater.shared.sparkleUpdater.sessionInProgress == false)
    }
}
