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
            AppUpdater.clearUserDefaultsFeedURL(defaults)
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

    @Test func doesNotStartWhenAskedNotTo() throws {
        try withScratchDefaults { defaults in
            let updater = AppUpdater(
                startingUpdater: false, defaults: defaults, bundle: Bundle(for: StackNestAppDelegate.self))
            #expect(updater.canCheckForUpdates == false)
        }
    }
}
