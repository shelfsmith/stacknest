// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppKit
import AppCore
import LibraryStore
import StackroomFormat
@testable import StackNest

/// 画像として読めないデータでは、今の表紙のファイルを置き換えない。
@Suite("読めないデータを表紙にしない")
@MainActor
struct UnreadableCoverTests {
    private static let text = Data("not an image".utf8)

    /// `p1.jpg`・`p2.jpg` を持つフォルダ本 1 冊と、今の表紙を置いた書庫。
    private struct Fixture {
        let root: URL
        let state: AppState
        let db: Database
        let folder: URL
        let thumb: URL
        let before: Data

        @MainActor
        init(p1: Data, p2: Data, coverImageName: String? = nil) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("uc-\(UUID().uuidString)")
            folder = root.appendingPathComponent("book")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try p1.write(to: folder.appendingPathComponent("p1.jpg"))
            try p2.write(to: folder.appendingPathComponent("p2.jpg"))
            let bundle = root.appendingPathComponent("lib.stacknest")
            thumb = bundle.appendingPathComponent("Thumbnails/1/thumbnail.jpg")
            try FileManager.default.createDirectory(
                at: thumb.deletingLastPathComponent(), withIntermediateDirectories: true)
            before = try UnreadableCoverTests.jpeg(gray: 0.1)
            try before.write(to: thumb)
            db = try Database.openInMemory()
            try db.migrate()
            try db.insertBook(BookRecord(id: 1, title: "B", path: folder.path,
                                         coverImageName: coverImageName, dateAdded: Date()))
            state = AppState(bundleURL: bundle)
            try state.finishOpening(db: db)
        }

        var cover: Data? { try? Data(contentsOf: thumb) }
        func coverName() throws -> String? { try db.fetchBook(id: 1)?.coverImageName }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private static func jpeg(gray: CGFloat) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<32 { for y in 0..<32 {
            rep.setColor(NSColor(deviceRed: gray, green: gray, blue: gray, alpha: 1), atX: x, y: y)
        } }
        return try #require(rep.representation(using: .jpeg, properties: [:]))
    }

    @Test("選んだ画像が読めなければ投げて、表紙も DB の名前も変えない")
    func namedImageThatIsUnreadable() async throws {
        let f = try Fixture(p1: Self.jpeg(gray: 0.5), p2: Self.text, coverImageName: "p1.jpg")
        defer { f.cleanup() }
        await #expect(throws: CoverRefreshError.noCoverImage) {
            try await f.state.setCoverImageName("p2.jpg", for: 1, undoManager: nil)
        }
        #expect(f.cover == f.before)
        #expect(try f.coverName() == "p1.jpg")
        #expect(!f.state.undoManager.canUndo)
    }

    /// 画像の選択の結果。表紙の確定が `failure` を投げたときに、出したエラーと切り抜きの書き込みを記録する。
    private func pick(cropRect: CGRect?, failure: (any Error)?) async -> (errors: [AppError], crops: [String]) {
        var errors: [AppError] = []
        var crops: [String] = []
        await DetailPaneView.applyPickedCover(
            entry: "p2.jpg", cropRect: cropRect, bookID: 1,
            setCover: { name, id in
                #expect(name == "p2.jpg" && id == 1)
                if let failure { throw failure }
            },
            setCrop: { _, _ in crops.append("set") },
            clearCrop: { _ in crops.append("clear") },
            onError: { errors.append($0) })
        return (errors, crops)
    }

    @Test("選んだ画像が読めなければ理由を出し、切り抜きは変えない")
    func pickingAnUnreadableImageShowsTheReason() async throws {
        for cropRect in [nil, CGRect(x: 0, y: 0, width: 0.5, height: 1)] {
            let result = await pick(cropRect: cropRect, failure: CoverRefreshError.noCoverImage)
            #expect(result.errors.count == 1)
            guard case .unreadableCoverImage? = result.errors.first else {
                Issue.record("expected .unreadableCoverImage")
                continue
            }
            #expect(result.crops.isEmpty)
        }
    }

    @Test("画像の選択のほかの失敗は黙って戻り、成功なら切り抜きを書く")
    func pickingAnImageOtherwiseIsQuiet() async throws {
        let failed = await pick(cropRect: nil, failure: CocoaError(.fileWriteUnknown))
        #expect(failed.errors.isEmpty && failed.crops.isEmpty)
        let whole = await pick(cropRect: nil, failure: nil)
        #expect(whole.errors.isEmpty && whole.crops == ["clear"])
        let cropped = await pick(cropRect: CGRect(x: 0, y: 0, width: 0.5, height: 1), failure: nil)
        #expect(cropped.errors.isEmpty && cropped.crops == ["set"])
    }

    @Test("自動に戻すときに読めなければ、表紙は残し DB は自動にする")
    func automaticImageThatIsUnreadable() async throws {
        let f = try Fixture(p1: Self.text, p2: Self.jpeg(gray: 0.5), coverImageName: "p2.jpg")
        defer { f.cleanup() }
        try await f.state.setCoverImageName(nil, for: 1, undoManager: nil)
        #expect(f.cover == f.before)
        #expect(try f.coverName() == nil)
    }

    @Test("画像を取り出せないときは、今までどおり DB の更新を続ける")
    func extractionFailureStillUpdatesTheName() async throws {
        let f = try Fixture(p1: Self.jpeg(gray: 0.5), p2: Self.jpeg(gray: 0.9))
        defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.folder)
        try await f.state.setCoverImageName("p2.jpg", for: 1, undoManager: nil)
        #expect(f.cover == f.before)
        #expect(try f.coverName() == "p2.jpg")
    }

    /// 取り出し自体が「表紙の画像が無い」で終わるのは、画像が読めないのとは別の失敗。
    @Test("表紙の画像が無い本では、名前を指定しても今までどおり DB の更新を続ける")
    func aBookWithoutACoverStillUpdatesTheName() async throws {
        let f = try Fixture(p1: Self.jpeg(gray: 0.5), p2: Self.jpeg(gray: 0.9))
        defer { f.cleanup() }
        let epub = try RemoteOpenCancellationTests.makeMinimalEPUB(in: f.root)
        try f.db.updateBookPath(id: 1, newPath: epub.path)
        try f.state.refreshDisplayedBooks()
        await #expect(throws: CoverRefreshError.noCoverImage) {
            _ = try await CoverRefresher.extractCoverData(sourceURL: epub, preferredName: "p2.jpg")
        }
        try await f.state.setCoverImageName("p2.jpg", for: 1, undoManager: nil)
        #expect(f.cover == f.before)
        #expect(try f.coverName() == "p2.jpg")
    }

    @Test("選んだ画像が読めなければ、表紙のキャッシュを捨てない")
    func anUnreadableImageKeepsTheCachedCover() async throws {
        let f = try Fixture(p1: Self.jpeg(gray: 0.5), p2: Self.text)
        defer { f.cleanup() }
        let loader = try #require(f.state.thumbnailLoader)
        let cached = try #require(await loader.thumbnail(for: 1, maxPixelSize: 400))
        await #expect(throws: CoverRefreshError.noCoverImage) {
            try await f.state.setCoverImageName("p2.jpg", for: 1, undoManager: nil)
        }
        #expect(await loader.thumbnail(for: 1, maxPixelSize: 400) === cached)
        // The same check notices a purge.
        try await f.state.setCoverImageName("p1.jpg", for: 1, undoManager: nil)
        #expect(await loader.thumbnail(for: 1, maxPixelSize: 400) !== cached)
    }

    @Test("外部の画像が読めなければ投げて、表紙も DB の名前も変えない")
    func externalImageThatIsUnreadable() async throws {
        let f = try Fixture(p1: Self.jpeg(gray: 0.5), p2: Self.jpeg(gray: 0.9), coverImageName: "p1.jpg")
        defer { f.cleanup() }
        await #expect(throws: CoverRefreshError.noCoverImage) {
            try await f.state.setExternalCover(bookID: 1, imageData: Self.text, cropRect: nil, undoManager: nil)
        }
        #expect(f.cover == f.before)
        #expect(try f.coverName() == "p1.jpg")
    }

    /// 動画として開けないファイルから場面は作れない（読めないデータが書き込みまで届くことはない）。
    @Test("動画の場面を作れなければ投げて、表紙も DB の名前も変えない")
    func videoSceneThatIsUnreadable() async throws {
        let f = try Fixture(p1: Self.jpeg(gray: 0.5), p2: Self.jpeg(gray: 0.9))
        defer { f.cleanup() }
        let video = f.root.appendingPathComponent("v.mp4")
        try Self.text.write(to: video)
        try f.db.updateBookPath(id: 1, newPath: video.path)
        try f.state.refreshDisplayedBooks()
        await #expect(throws: (any Error).self) {
            try await f.state.setVideoSceneCover(bookID: 1, seconds: 1, undoManager: nil)
        }
        #expect(f.cover == f.before)
        #expect(try f.coverName() == nil)
    }

    @Test("表紙の作り直しで読めなければ、表紙は残る")
    func regenerationOfAnUnreadableImage() async throws {
        let f = try Fixture(p1: Self.text, p2: Self.jpeg(gray: 0.5))
        defer { f.cleanup() }
        let book = try #require(f.state.displayedBooks.first)
        await f.state.regenerateThumbnail(for: book)
        #expect(f.cover == f.before)
        #expect(f.state.coverVersionByBook[1] == nil)
    }

    @Test("取り消し・やり直しで読めなければ、表紙は残し DB は進める")
    func undoAndRedoWithUnreadableImages() async throws {
        let f = try Fixture(p1: Self.text, p2: Self.jpeg(gray: 0.5))
        defer { f.cleanup() }
        try await f.state.setCoverImageName("p2.jpg", for: 1, undoManager: nil)
        let chosen = try #require(f.cover)
        #expect(chosen != f.before)

        var version = f.state.undoStateVersion
        f.state.undoManager.undo()
        try await waitUntil("undo") { f.state.undoStateVersion > version }
        #expect(f.cover == chosen)
        #expect(try f.coverName() == nil)

        try Self.text.write(to: f.folder.appendingPathComponent("p2.jpg"))
        version = f.state.undoStateVersion
        f.state.undoManager.redo()
        try await waitUntil("redo") { f.state.undoStateVersion > version }
        #expect(f.cover == chosen)
        #expect(try f.coverName() == "p2.jpg")
    }
}
