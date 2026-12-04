// SPDX-License-Identifier: MIT
import Foundation
import Testing
import StackNestL10n
@testable import StackNest

/// G69: 第三者のライセンスの全文（ThirdPartyNotices.txt）が配る app に入り、ヘルプから開けること。
///
/// 試験はホストの app の中で走るので、`StackNestAppDelegate` の bundle が StackNest.app そのものになる。
@Suite struct ThirdPartyNoticesTests {
    private var appBundle: Bundle { Bundle(for: StackNestAppDelegate.self) }

    @Test func theAppBundleContainsTheNotices() throws {
        let url = try #require(appBundle.url(forResource: "ThirdPartyNotices", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("Package: Sparkle"))
        #expect(text.contains("Package: GRDB.swift"))
        #expect(text.contains("EXTERNAL LICENSES"))
    }

    @Test(arguments: [L10nLangCase.ja, .en])
    func theHelpOpensTheBundledNotices(_ lang: L10nLangCase) throws {
        let blocks = HelpContent.sections(for: lang.value).flatMap(\.blocks)
        let files = blocks.compactMap { block -> String? in
            if case .bundledFile(_, let resource) = block { return resource }
            return nil
        }
        #expect(files == [HelpContent.thirdPartyNoticesResource])
        let name = (HelpContent.thirdPartyNoticesResource as NSString).deletingPathExtension
        let ext = (HelpContent.thirdPartyNoticesResource as NSString).pathExtension
        #expect(appBundle.url(forResource: name, withExtension: ext) != nil)
    }

    @Test func sparkleIsCreditedAsAppUpdatesNotSilentAutoUpdate() {
        let ja = HelpContent.ja.flatMap(\.blocks)
        let en = HelpContent.en.flatMap(\.blocks)
        let sparkleLabel: ([HelpBlock]) -> String? = { blocks in
            blocks.compactMap { block -> String? in
                if case .link(let label, let url) = block, url.contains("sparkle-project") { return label }
                return nil
            }.first
        }
        #expect(sparkleLabel(ja)?.contains("アプリのアップデート") == true)
        #expect(sparkleLabel(ja)?.contains("自動更新") == false)
        #expect(sparkleLabel(en)?.lowercased().contains("app updates") == true)
    }
}

/// `L10nLang` を試験の引数に使うための写し（`L10nLang` は StackNestL10n にあり CustomTestStringConvertible でない）。
enum L10nLangCase: String, CaseIterable, Sendable {
    case ja, en
    var value: L10nLang { self == .ja ? .ja : .en }
}
