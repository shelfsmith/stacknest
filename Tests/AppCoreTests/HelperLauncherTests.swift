// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
@testable import AppCore
import LibraryStore

/// `HelperLauncher.launch` は `@MainActor` の static var（テスト用の継ぎ目）を差し替えるため、
/// 並行実行させると他テストの上書きと競合する。`.serialized` で直列化する
/// （前例: `Tests/LibraryServerTests/ImportConfigEndpointTests.swift`）。
@Suite("HelperLauncherTests", .serialized)
struct HelperLauncherTests {
    private func makeBook(path: String?, coverPath: String) -> BookRow {
        BookRow(
            id: 1,
            title: "test",
            author: nil,
            genre: nil,
            path: path,
            dateAdded: Date(),
            playDate: nil,
            bookType: 0,
            fileType: 0,
            pages: nil,
            rating: 0,
            unseen: false,
            keywordA: nil,
            keywordB: nil,
            keywordC: nil,
            neta: nil
        )
    }

    /// `HelperLauncher.launch` を「呼ばれたことだけ記録する」ものに差し替える。
    /// 呼び出し元は必ず `defer` で復元すること（既定の `NSWorkspace` 経由の起動は
    /// 開発機で実在アプリを開いてしまうため、テストからは絶対に走らせない）。
    @MainActor
    private func recordingLaunch(into calls: RecordedCalls) -> (URL, URL) -> Void {
        { fileURL, viewerURL in
            calls.entries.append((fileURL: fileURL, viewerURL: viewerURL))
        }
    }

    /// launch 呼び出しを溜めるための箱。クロージャからの capture 用に reference 型にする。
    @MainActor
    private final class RecordedCalls {
        var entries: [(fileURL: URL, viewerURL: URL)] = []
    }

    @Test @MainActor
    func returnsErrorWhenViewerNotSet() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        // book file は実在させて「file 不在」error を回避し、「viewer 未設定」error path を test
        let tempZip = FileManager.default.temporaryDirectory
            .appending(path: "HelperLauncher-\(UUID().uuidString).zip")
        try Data().write(to: tempZip)
        defer { try? FileManager.default.removeItem(at: tempZip) }
        let book = makeBook(path: tempZip.path(percentEncoded: false), coverPath: "/some/cover.jpg")
        let err = HelperLauncher.open(book: book, settings: settings)
        guard let err else {
            Issue.record("Expected non-nil AppError, got nil")
            return
        }
        if case let .launchFailed(_, reason) = err {
            #expect(reason.contains("設定"))
            #expect(reason.contains("⌘,"))
            #expect(reason.contains("アーカイブ"))  // category 名が含まれる
        } else {
            Issue.record("Expected .launchFailed, got \(err)")
        }
        #expect(calls.entries.isEmpty)  // viewer 未設定で弾かれているので launch には到達しない
    }

    @Test @MainActor
    func returnsErrorWhenBookHasNoPath() {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        settings.externalViewerAppPath = "/System/Applications/Preview.app"
        let book = makeBook(path: nil, coverPath: "")
        let err = HelperLauncher.open(book: book, settings: settings)
        guard let err else {
            Issue.record("Expected non-nil AppError, got nil")
            return
        }
        if case let .launchFailed(_, reason) = err {
            #expect(reason.contains("パスが設定されていません"))
        } else {
            Issue.record("Expected .launchFailed, got \(err)")
        }
        #expect(calls.entries.isEmpty)  // path 不在で弾かれているので launch には到達しない
    }

    @Test @MainActor
    func returnsErrorWhenViewerMissing() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        settings.externalViewerAppPath = "/Applications/NoSuchApp\(UUID().uuidString).app"
        // book file は実在させて「file 不在」error を回避し、「viewer 実体不在」error path を test
        let tempZip = FileManager.default.temporaryDirectory
            .appending(path: "HelperLauncher-\(UUID().uuidString).zip")
        try Data().write(to: tempZip)
        defer { try? FileManager.default.removeItem(at: tempZip) }
        let book = makeBook(path: tempZip.path(percentEncoded: false), coverPath: "")
        let err = HelperLauncher.open(book: book, settings: settings)
        guard let err else {
            Issue.record("Expected non-nil AppError, got nil")
            return
        }
        if case let .launchFailed(_, reason) = err {
            #expect(reason.contains("外部ビューアが見つかりません"))
            #expect(reason.contains("再選択"))
        } else {
            Issue.record("Expected .launchFailed, got \(err)")
        }
        #expect(calls.entries.isEmpty)  // viewer 実体不在で弾かれているので launch には到達しない
    }

    @Test @MainActor
    func returnsErrorWhenFileMissing() {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        settings.externalViewerAppPath = "/System/Applications/Preview.app"
        let book = makeBook(path: "/nonexistent/path/\(UUID().uuidString).zip", coverPath: "")
        let err = HelperLauncher.open(book: book, settings: settings)
        guard let err else {
            Issue.record("Expected non-nil AppError, got nil")
            return
        }
        if case let .launchFailed(_, reason) = err {
            #expect(reason.contains("ファイルが見つかりません"))
        } else {
            Issue.record("Expected .launchFailed, got \(err)")
        }
        #expect(calls.entries.isEmpty)  // file 不在で弾かれているので launch には到達しない
    }

    @Test @MainActor
    func dispatchesToCategoryOverrideForArchive() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let settings = ViewerSettings(defaults: suite)
        settings.externalViewerAppPath = "/System/Applications/Preview.app"
        settings.categoryViewerPaths[.archive] = "/System/Applications/TextEdit.app"
        // resolvedViewerPath は archive override を返すはず
        #expect(settings.resolvedViewerPath(for: .archive) == "/System/Applications/TextEdit.app")
    }

    @Test @MainActor
    func dispatchesToDefaultWhenCategoryUnset() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let settings = ViewerSettings(defaults: suite)
        settings.externalViewerAppPath = "/System/Applications/Preview.app"
        // image category は未設定 → default に fallback
        #expect(settings.resolvedViewerPath(for: .image) == "/System/Applications/Preview.app")
    }

    @Test @MainActor
    func errorMessageMentionsCategoryWhenUnset() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        let tempImage = FileManager.default.temporaryDirectory
            .appending(path: "HelperLauncher-\(UUID().uuidString).jpg")
        try Data().write(to: tempImage)
        defer { try? FileManager.default.removeItem(at: tempImage) }
        let book = makeBook(path: tempImage.path(percentEncoded: false), coverPath: "")
        let err = HelperLauncher.open(book: book, settings: settings)
        guard let err, case let .launchFailed(_, reason) = err else {
            Issue.record("Expected .launchFailed")
            return
        }
        // image category の displayName が含まれる
        #expect(reason.contains("画像"))
        #expect(calls.entries.isEmpty)  // viewer 未設定で弾かれているので launch には到達しない
    }

    @Test("G54-S2b: EPUB は専用指定のアプリで開く")
    @MainActor
    func epubUsesItsOwnViewer() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        // .text の category override を別アプリに設定 -- EPUB の専用指定に負けることを確かめたい対照。
        // 実在確認は HelperLauncher 内で fileExists により行われるだけで、launch は継ぎ目経由なので
        // 実際に起動されることはない。
        settings.categoryViewerPaths[.text] = "/System/Applications/TextEdit.app"
        settings.epubViewerAppPath = "/System/Applications/Preview.app"
        let tempEPUB = FileManager.default.temporaryDirectory
            .appending(path: "HelperLauncher-\(UUID().uuidString).epub")
        try Data().write(to: tempEPUB)
        defer { try? FileManager.default.removeItem(at: tempEPUB) }
        let book = makeBook(path: tempEPUB.path(percentEncoded: false), coverPath: "")
        let err = HelperLauncher.open(book: book, settings: settings)
        // 専用指定（実在パス）が選ばれるので、起動は成功しエラーは返らない。
        #expect(err == nil)
        // 継ぎ目で記録した実際の呼び出しを直接見て、category override（TextEdit）ではなく
        // 専用指定（Preview）が渡されたことを確かめる -- 「エラーが返らない」だけでは
        // category override が選ばれていても同じ結果になり証拠にならなかったため、ここを強化した。
        guard let call = calls.entries.first else {
            Issue.record("Expected launch to be called once, got none")
            return
        }
        #expect(calls.entries.count == 1)
        // URL(fileURLWithPath:) はアプリバンドルのような directory を末尾 "/" 付きで正規化するため、
        // 期待値も同じ経路で作って比較する（生文字列比較だと trailing slash の有無で誤って落ちる）。
        #expect(call.viewerURL == URL(fileURLWithPath: "/System/Applications/Preview.app"))
        #expect(call.fileURL == URL(fileURLWithPath: tempEPUB.path(percentEncoded: false)))
    }

    @Test("G54-S2b: EPUB の専用指定が実在しなければ、category 側ではなく専用指定側のエラーになる")
    @MainActor
    func epubUsesItsOwnViewerNotCategoryOverride() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        // .text の category override は実在するアプリにしておく
        settings.categoryViewerPaths[.text] = "/System/Applications/TextEdit.app"
        // EPUB 専用指定だけを実在しないパスにする
        let missingViewerPath = "/Applications/NoSuchApp\(UUID().uuidString).app"
        settings.epubViewerAppPath = missingViewerPath
        let tempEPUB = FileManager.default.temporaryDirectory
            .appending(path: "HelperLauncher-\(UUID().uuidString).epub")
        try Data().write(to: tempEPUB)
        defer { try? FileManager.default.removeItem(at: tempEPUB) }
        let book = makeBook(path: tempEPUB.path(percentEncoded: false), coverPath: "")
        let err = HelperLauncher.open(book: book, settings: settings)
        guard let err else {
            Issue.record("Expected non-nil AppError, got nil")
            return
        }
        if case let .launchFailed(_, reason) = err {
            // category override（実在する TextEdit）ではなく、専用指定（実在しないパス）が
            // 選ばれていることが、このエラーメッセージ（専用指定のパスを含む）で分かる。
            #expect(reason.contains("外部ビューアが見つかりません"))
            #expect(reason.contains(missingViewerPath))
        } else {
            Issue.record("Expected .launchFailed, got \(err)")
        }
        #expect(calls.entries.isEmpty)  // viewer 実体不在で弾かれているので launch には到達しない
    }

    @Test @MainActor
    func errorMessageMentionsFolderCategory() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let settings = ViewerSettings(defaults: suite)
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "HelperLauncher-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let book = makeBook(path: tempDir.path(percentEncoded: false), coverPath: "")
        let err = HelperLauncher.open(book: book, settings: settings)
        guard let err, case let .launchFailed(_, reason) = err else {
            Issue.record("Expected .launchFailed")
            return
        }
        #expect(reason.contains("フォルダ"))
        #expect(calls.entries.isEmpty)  // viewer 未設定で弾かれているので launch には到達しない
    }

    // MARK: - G60: 参照ファイルを開く

    private func makeFakeViewer(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString).app", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// G60 v3: 偽アプリに StackNest への対応の宣言（`StackNestViewerSupport`）を書く。
    private func declareReferenceSupport(_ app: URL) throws {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.viewer",
            StackNestViewerSupport.infoPlistKey: [StackNestViewerSupport.versionsKey: [1]],
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    @Test @MainActor
    func referenceViewerForALocalBookIsTheBooksViewer() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let viewer = try makeFakeViewer("ArchiveViewer")
        defer { try? FileManager.default.removeItem(at: viewer) }
        try declareReferenceSupport(viewer)
        let settings = ViewerSettings(defaults: suite)
        settings.categoryViewerPaths[.archive] = viewer.path
        let ref = URL(fileURLWithPath: "/tmp/本の題名.stacknestbook")

        let resolved = try #require(HelperLauncher.referenceViewer(bookPath: "/lib/a.zip", settings: settings))
        #expect(resolved.appURL.path == viewer.path)
        #expect(HelperLauncher.openReference(ref, viewer: resolved) == nil)
        #expect(calls.entries.count == 1)
        #expect(calls.entries.first?.fileURL == ref)
        #expect(calls.entries.first?.viewerURL.path == viewer.path)
    }

    /// リモートの画像の EPUB は「画像の本」の外部ビューア（アーカイブの指定）で開く。EPUB 用の指定は使わない。
    @Test @MainActor
    func referenceViewerForImageEPUBIsTheArchiveViewer() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let archiveViewer = try makeFakeViewer("ArchiveViewer")
        let epubViewer = try makeFakeViewer("EPUBViewer")
        defer {
            try? FileManager.default.removeItem(at: archiveViewer)
            try? FileManager.default.removeItem(at: epubViewer)
        }
        try declareReferenceSupport(archiveViewer)
        try declareReferenceSupport(epubViewer)
        let settings = ViewerSettings(defaults: suite)
        settings.categoryViewerPaths[.archive] = archiveViewer.path
        settings.epubViewerAppPath = epubViewer.path

        #expect(HelperLauncher.referenceViewer(bookPath: "comic.epub", settings: settings)?.appURL.path
                == archiveViewer.path)
    }

    @Test @MainActor
    func referenceViewerWithoutAViewerIsNil() {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let settings = ViewerSettings(defaults: suite)

        #expect(HelperLauncher.referenceViewer(bookPath: "/lib/a.zip", settings: settings) == nil)
    }

    /// PDF は .text に分類されるが、参照ファイルはアーカイブの外部ビューアで開く（テキストの指定は使わない）。
    @Test @MainActor
    func referenceViewerForPDFIsTheArchiveViewer() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let archiveViewer = try makeFakeViewer("ArchiveViewer")
        let textViewer = try makeFakeViewer("TextViewer")
        defer {
            try? FileManager.default.removeItem(at: archiveViewer)
            try? FileManager.default.removeItem(at: textViewer)
        }
        try declareReferenceSupport(archiveViewer)
        try declareReferenceSupport(textViewer)
        let settings = ViewerSettings(defaults: suite)
        settings.categoryViewerPaths[.archive] = archiveViewer.path
        settings.categoryViewerPaths[.text] = textViewer.path

        #expect(HelperLauncher.referenceViewer(bookPath: "/lib/a.pdf", settings: settings)?.appURL.path
                == archiveViewer.path)
    }

    /// G60 v3: 起動は確かめたビューア（`viewer.appURL`）そのもの。設定を引き直さない（設定が変わっても確かめたアプリへ）。
    @Test @MainActor
    func openReferenceWithAViewerLaunchesThatViewerNotTheSettings() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let checked = try makeFakeViewer("CheckedViewer")
        let other = try makeFakeViewer("OtherViewer")
        defer {
            try? FileManager.default.removeItem(at: checked)
            try? FileManager.default.removeItem(at: other)
        }
        try declareReferenceSupport(checked)
        let settings = ViewerSettings(defaults: suite)
        settings.categoryViewerPaths[.archive] = checked.path
        let viewer = try #require(HelperLauncher.referenceViewer(bookPath: "/lib/a.zip", settings: settings))
        settings.categoryViewerPaths[.archive] = other.path  // 確認の後に設定が変わった
        let ref = URL(fileURLWithPath: "/tmp/x.stacknestbook")

        #expect(HelperLauncher.openReference(ref, viewer: viewer) == nil)
        #expect(calls.entries.count == 1)
        #expect(calls.entries.first?.fileURL == ref)
        #expect(calls.entries.first?.viewerURL.path == checked.path)
    }

    /// 確かめた後でビューアが消えていたら起動しない（理由付きで失敗する）。
    @Test @MainActor
    func openReferenceWithAVanishedViewerFails() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let calls = RecordedCalls()
        let originalLaunch = HelperLauncher.launch
        defer { HelperLauncher.launch = originalLaunch }
        HelperLauncher.launch = recordingLaunch(into: calls)
        let viewer = try makeFakeViewer("GoneViewer")
        try declareReferenceSupport(viewer)
        let settings = ViewerSettings(defaults: suite)
        settings.categoryViewerPaths[.archive] = viewer.path
        let resolved = try #require(HelperLauncher.referenceViewer(bookPath: "/lib/a.zip", settings: settings))
        try FileManager.default.removeItem(at: viewer)

        let err = HelperLauncher.openReference(URL(fileURLWithPath: "/tmp/x.stacknestbook"), viewer: resolved)
        guard case let .launchFailed(_, reason)? = err else {
            Issue.record("Expected .launchFailed, got \(String(describing: err))"); return
        }
        #expect(reason.contains(viewer.path))
        #expect(calls.entries.isEmpty)
    }


    // MARK: - G60 最終レビュー M-1: リモートの本は manifest の format で種類を決める

    /// manifest の format → 参照ファイルを渡すビューアの種類。archive・folder・image はそのまま、
    /// それ以外（PDF の text、動画、画像の EPUB、未知の値）はアーカイブの指定。
    @Test func referenceCategoryFromManifestFormat() {
        #expect(HelperLauncher.referenceCategory(manifestFormat: "archive") == .archive)
        #expect(HelperLauncher.referenceCategory(manifestFormat: "folder") == .folder)
        #expect(HelperLauncher.referenceCategory(manifestFormat: "image") == .image)
        #expect(HelperLauncher.referenceCategory(manifestFormat: "text") == .archive)
        #expect(HelperLauncher.referenceCategory(manifestFormat: "video") == .archive)
        #expect(HelperLauncher.referenceCategory(manifestFormat: "epub") == .archive)
        #expect(HelperLauncher.referenceCategory(manifestFormat: "") == .archive)
        #expect(HelperLauncher.referenceCategory(manifestFormat: "unknown") == .archive)
    }

    /// フォルダとアーカイブに別のビューアを設定しているとき、種類 `.folder` の参照ファイルはフォルダのビューアで開く
    /// （リモートのフォルダの本は filename に拡張子が無く、パスから決めるとアーカイブに倒れていた）。
    @Test @MainActor
    func referenceViewerWithFolderCategoryIsTheFolderViewer() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let archiveViewer = try makeFakeViewer("ArchiveViewer")
        let folderViewer = try makeFakeViewer("FolderViewer")
        defer {
            try? FileManager.default.removeItem(at: archiveViewer)
            try? FileManager.default.removeItem(at: folderViewer)
        }
        try declareReferenceSupport(archiveViewer)
        try declareReferenceSupport(folderViewer)
        let settings = ViewerSettings(defaults: suite)
        settings.categoryViewerPaths[.archive] = archiveViewer.path
        settings.categoryViewerPaths[.folder] = folderViewer.path
        let category = HelperLauncher.referenceCategory(manifestFormat: "folder")

        #expect(HelperLauncher.referenceViewer(category: category, settings: settings)?.appURL.path
                == folderViewer.path)
    }


    /// 種類で引くとき、そのビューアが未設定・実在しない・対応を宣言していなければ nil。
    @Test @MainActor
    func referenceViewerByCategory() throws {
        let temp = TemporaryDefaults("test")
        defer { temp.remove() }
        let suite = temp.defaults
        let settings = ViewerSettings(defaults: suite)
        #expect(HelperLauncher.referenceViewer(category: .folder, settings: settings) == nil, "何も設定していない")
        settings.categoryViewerPaths[.folder] = FileManager.default.temporaryDirectory
            .appendingPathComponent("Missing-\(UUID().uuidString).app").path
        #expect(HelperLauncher.referenceViewer(category: .folder, settings: settings) == nil, "実在しない")
        let folderViewer = try makeFakeViewer("FolderViewer")
        defer { try? FileManager.default.removeItem(at: folderViewer) }
        settings.categoryViewerPaths[.folder] = folderViewer.path
        #expect(HelperLauncher.referenceViewer(category: .folder, settings: settings) == nil, "実在するが対応の宣言が無い")
        try declareReferenceSupport(folderViewer)
        #expect(HelperLauncher.referenceViewer(category: .folder, settings: settings)?.formatVersion == 1)
    }

    // MARK: - 起動の完了を待つ

    private struct OpenError: Error {}

    @Test @MainActor func waitForCompletionReturnsWhenTheAppOpened() async throws {
        try await HelperLauncher.waitForCompletion(timeout: .seconds(600)) { $0(nil) }
    }

    @Test @MainActor func waitForCompletionThrowsTheOpenError() async {
        await #expect(throws: OpenError.self) {
            try await HelperLauncher.waitForCompletion(timeout: .seconds(600)) { done in
                DispatchQueue.global().async { done(OpenError()) }
            }
        }
    }

    /// 完了の知らせが来なければ、上限で失敗として戻る。後から来た知らせは無視する。
    @Test @MainActor func waitForCompletionGivesUpAndIgnoresALateReport() async {
        var report: (@Sendable ((any Error)?) -> Void)?
        await #expect(throws: HelperLauncher.LaunchTimeout.self) {
            try await HelperLauncher.waitForCompletion(timeout: .milliseconds(20)) { report = $0 }
        }
        report?(nil)
        report?(OpenError())
    }
}
