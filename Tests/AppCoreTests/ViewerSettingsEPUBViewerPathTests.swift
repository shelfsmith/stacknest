// SPDX-License-Identifier: MIT
import Foundation
import Testing
import StackNestTestSupport
@testable import AppCore

/// G54-S2b: EPUB だけ外部ビューアを別に指定できる。
/// `BookCategory` は `pdf` `epub` `txt` `md` `rtf` をまとめて `.text` に入れるので、
/// 分類を増やさずに**解決の 1 か所**で拡張子を見て分ける。
@MainActor
@Suite("G54-S2b: EPUB 専用の外部ビューア指定")
struct ViewerSettingsEPUBViewerPathTests {
    /// 呼んだ試験が `temp.remove()` で片付ける。
    private func makeSettings() -> (ViewerSettings, TemporaryDefaults) {
        let temp = TemporaryDefaults("g54s2b")
        return (ViewerSettings(defaults: temp.defaults), temp)
    }

    @Test("既定は未設定")
    func defaultsToNil() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        #expect(s.epubViewerAppPath == nil)
    }

    @Test("EPUB の専用指定が在れば、それを返す")
    func epubOverrideWins() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.externalViewerAppPath = "/Applications/Default.app"
        s.categoryViewerPaths[.text] = "/Applications/Text.app"
        s.epubViewerAppPath = "/Applications/Books.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.epub", category: .text) == "/Applications/Books.app")
    }

    @Test("大文字の拡張子でも効く")
    func caseInsensitive() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.epubViewerAppPath = "/Applications/Books.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/A.EPUB", category: .text) == "/Applications/Books.app")
    }

    @Test("専用指定が無ければ テキスト を飛ばして既定へ落ちる")
    func fallsBackToDefaultSkippingCategory() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.externalViewerAppPath = "/Applications/Default.app"
        s.categoryViewerPaths[.text] = "/Applications/Text.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.epub", category: .text) == "/Applications/Default.app")
    }

    @Test("専用指定が空文字でも テキスト を飛ばして既定へ落ちる")
    func emptyOverrideIsIgnored() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.externalViewerAppPath = "/Applications/Default.app"
        s.epubViewerAppPath = ""
        s.categoryViewerPaths[.text] = "/Applications/Text.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.epub", category: .text) == "/Applications/Default.app")
    }

    @Test("テキスト の指定が在っても EPUB はそれを使わない（既定も未設定なら nil）")
    func textOverrideAloneIsNeverUsedForEPUB() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.categoryViewerPaths[.text] = "/Applications/Text.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.epub", category: .text) == nil)
    }

    @Test("どちらも無ければ既定へ落ちる")
    func fallsBackToDefault() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.externalViewerAppPath = "/Applications/Default.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.epub", category: .text) == "/Applications/Default.app")
    }

    @Test("PDF と txt は EPUB の指定に引っぱられない")
    func otherTextFormatsAreUnaffected() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.categoryViewerPaths[.text] = "/Applications/Text.app"
        s.epubViewerAppPath = "/Applications/Books.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.pdf", category: .text) == "/Applications/Text.app")
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.txt", category: .text) == "/Applications/Text.app")
    }

    @Test("EPUB 以外の分類にも影響しない")
    func nonTextCategoriesAreUnaffected() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.categoryViewerPaths[.archive] = "/Applications/Comic.app"
        s.epubViewerAppPath = "/Applications/Books.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/a.zip", category: .archive) == "/Applications/Comic.app")
    }

    @Test("拡張子が epub でも分類が folder なら専用指定を見ない")
    func folderNamedLikeEPUBIsUnaffected() {
        let (s, temp) = makeSettings()
        defer { temp.remove() }
        s.categoryViewerPaths[.folder] = "/Applications/Folder.app"
        s.epubViewerAppPath = "/Applications/Books.app"
        #expect(s.resolvedViewerPath(forPath: "/tmp/展開済み.epub", category: .folder) == "/Applications/Folder.app")
    }

    @Test("専用指定が永続化される")
    func persists() {
        let temp = TemporaryDefaults("g54s2b-persist")
        defer { temp.remove() }
        let suite = temp.defaults
        let s = ViewerSettings(defaults: suite)
        s.epubViewerAppPath = "/Applications/Books.app"
        #expect(suite.string(forKey: "epubViewerAppPath") == "/Applications/Books.app")
        #expect(ViewerSettings(defaults: suite).epubViewerAppPath == "/Applications/Books.app")
    }

    @Test("nil を入れるとキーが消える")
    func clearingRemovesTheKey() {
        let temp = TemporaryDefaults("g54s2b-clear")
        defer { temp.remove() }
        let suite = temp.defaults
        let s = ViewerSettings(defaults: suite)
        s.epubViewerAppPath = "/Applications/Books.app"
        s.epubViewerAppPath = nil
        #expect(suite.object(forKey: "epubViewerAppPath") == nil)
        #expect(ViewerSettings(defaults: suite).epubViewerAppPath == nil)
    }
}
