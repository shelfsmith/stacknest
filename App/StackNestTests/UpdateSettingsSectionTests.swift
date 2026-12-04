// SPDX-License-Identifier: MIT
import Foundation
import SwiftUI
import Testing
@testable import StackNest

/// G69: 設定 ▸ 一般 ▸ 節「アップデート」の試験。
///
/// 本物の `AppUpdater` は Sparkle を通して作者の実物の defaults（`SUEnableAutomaticChecks`）に書くので、
/// ここでは偽の係を注入し、Sparkle には触らない（実物の値を書く試験は `AppUpdaterTests` の直列の suite だけ）。
@MainActor
@Suite("設定の節「アップデート」（G69）")
struct UpdateSettingsSectionTests {
    final class FakeUpdater: UpdateSettingsModel {
        var automaticallyChecksForUpdates = true
        var lastUpdateCheckDate: Date?
    }

    @Test("トグルの Binding は係の automaticallyChecksForUpdates に書く")
    func toggleWritesThrough() {
        let fake = FakeUpdater()
        let section = UpdateSettingsSection(updater: fake)
        #expect(section.automaticChecks.wrappedValue == true)
        section.automaticChecks.wrappedValue = false
        #expect(fake.automaticallyChecksForUpdates == false)
        section.automaticChecks.wrappedValue = true
        #expect(fake.automaticallyChecksForUpdates == true)
    }

    @Test("トグルの Binding は係の値を読む")
    func toggleReadsThrough() {
        let fake = FakeUpdater()
        fake.automaticallyChecksForUpdates = false
        #expect(UpdateSettingsSection(updater: fake).automaticChecks.wrappedValue == false)
    }

    @Test("一度も確認していなければ「まだ確認していません」")
    func lastCheckTextWhenNever() {
        #expect(UpdateSettingsText.lastCheck(nil) == "まだ確認していません")
    }

    @Test("確認した日時があればその日時を出す")
    func lastCheckTextWithDate() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(UpdateSettingsText.lastCheck(date) == date.formatted(date: .abbreviated, time: .shortened))
    }

    /// `-testLanguage ja` のままでも英訳を確かめられるよう、`en.lproj` を直に開いて引く。
    @Test("足した文言が en.lproj から英語で引ける")
    func englishStrings() throws {
        let path = try #require(Bundle.main.path(forResource: "en", ofType: "lproj"))
        let en = try #require(Bundle(path: path))
        let expected: [String: String] = [
            "アップデートを確認…": "Check for Updates…",
            "アップデート": "Updates",
            "アップデートを自動で確認する": "Automatically Check for Updates",
            "最後に確認した日時": "Last Checked",
            "まだ確認していません": "Never",
            "更新の確認では GitHub に接続します。Mac の情報は送りません。":
                "Checking for updates connects to GitHub. No information about your Mac is sent.",
        ]
        for (key, value) in expected {
            #expect(en.localizedString(forKey: key, value: key, table: "Localizable") == value, "\(key)")
        }
    }
}

/// G69: ヘルプの項「アップデート」（日英）。
@Suite("ヘルプの項「アップデート」（G69）")
struct UpdateHelpSectionTests {
    private func text(_ section: HelpSection) -> String {
        section.blocks.compactMap {
            switch $0 {
            case .para(let s), .bullet(let s): return s
            default: return nil
            }
        }.joined(separator: "\n")
    }

    @Test("日本語の項は GitHub への接続・Mac の情報を送らない・0.17.1 以前からの入れ替えを書く")
    func japanese() throws {
        let section = try #require(HelpContent.ja.first { $0.title == "アップデート" })
        let body = text(section)
        #expect(body.contains("アップデートを確認…"))
        #expect(body.contains("アップデートを自動で確認する"))
        #expect(body.contains("GitHub"))
        #expect(body.contains("Mac の情報は送りません"))
        #expect(body.contains("0.17.1"))
    }

    @Test("英語の項も同じ位置にあり、同じことを書く")
    func english() throws {
        let jaIndex = try #require(HelpContent.ja.firstIndex { $0.title == "アップデート" })
        let section = HelpContent.en[jaIndex]
        #expect(section.title == "Updates")
        let body = text(section)
        #expect(body.contains("Check for Updates…"))
        #expect(body.contains("Automatically Check for Updates"))
        #expect(body.contains("GitHub"))
        #expect(body.contains("0.17.1"))
    }
}
