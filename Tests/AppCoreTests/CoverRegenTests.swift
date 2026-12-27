// SPDX-License-Identifier: MIT
import Testing
import Foundation
import ArchiveAdapter
@testable import AppCore

@Suite struct CoverRegenTests {
    // classifyEntry
    @Test func nonExternalIsNotExternal() {
        #expect(CoverRegen.classifyEntry(wasExternal: false, externalThumbnailExists: false) == .notExternal)
        #expect(CoverRegen.classifyEntry(wasExternal: false, externalThumbnailExists: true) == .notExternal)
    }
    @Test func externalWithThumbnailIsPreserved() {
        #expect(CoverRegen.classifyEntry(wasExternal: true, externalThumbnailExists: true) == .preserveExternal)
    }
    @Test func externalWithoutThumbnailFallsBack() {
        #expect(CoverRegen.classifyEntry(wasExternal: true, externalThumbnailExists: false) == .fallbackToAuto)
    }

    // writeDecision — external race に負けるのが最優先、次に stale relink、どちらもなければ write
    @Test func writeWhenNoGuardTrips() {
        #expect(CoverRegen.writeDecision(liveIsExternal: false, liveThumbnailExists: false,
                                         snapshotPath: "/a", livePath: "/a") == .write)
    }
    @Test func skipWhenBecameExternalWithFile() {
        #expect(CoverRegen.writeDecision(liveIsExternal: true, liveThumbnailExists: true,
                                         snapshotPath: "/a", livePath: "/a") == .skipExternalRace)
    }
    @Test func externalRaceOnlyWhenFilePresent() {
        // external だがサムネ不在（＝fallback 継続中）は external race ではない
        #expect(CoverRegen.writeDecision(liveIsExternal: true, liveThumbnailExists: false,
                                         snapshotPath: "/a", livePath: "/a") == .write)
    }
    @Test func skipWhenPathChanged() {
        #expect(CoverRegen.writeDecision(liveIsExternal: false, liveThumbnailExists: false,
                                         snapshotPath: "/a", livePath: "/b") == .skipStaleRelink)
    }
    @Test func externalRaceBeatsStaleRelink() {
        #expect(CoverRegen.writeDecision(liveIsExternal: true, liveThumbnailExists: true,
                                         snapshotPath: "/a", livePath: "/b") == .skipExternalRace)
    }

    // shouldWritePageCount
    @Test func writePageCountWhenPathSame() {
        #expect(CoverRegen.shouldWritePageCount(snapshotPath: "/a", livePath: "/a") == true)
    }
    @Test func skipPageCountWhenPathChanged() {
        #expect(CoverRegen.shouldWritePageCount(snapshotPath: "/a", livePath: "/b") == false)
    }

    // Data that is not a readable image never replaces the cover on disk.

    /// `page.jpg` の中身が文字のフォルダ本と、空の Thumbnails の置き場所。
    private func makeUnreadableBook() throws -> (root: URL, book: URL, thumbnails: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cr-\(UUID().uuidString)")
        let book = root.appendingPathComponent("book")
        try FileManager.default.createDirectory(at: book, withIntermediateDirectories: true)
        try Data("not an image".utf8).write(to: book.appendingPathComponent("page.jpg"))
        return (root, book, root.appendingPathComponent("Thumbnails"))
    }

    @Test func regenerateKeepsTheCoverWhenTheDataIsNotAnImage() async throws {
        let (root, book, thumbnails) = try makeUnreadableBook()
        defer { try? FileManager.default.removeItem(at: root) }
        let thumb = thumbnails.appendingPathComponent("1/thumbnail.jpg")
        try FileManager.default.createDirectory(at: thumb.deletingLastPathComponent(), withIntermediateDirectories: true)
        let before = Data("current cover".utf8)
        try before.write(to: thumb)

        await #expect(throws: CoverRefreshError.noCoverImage) {
            try await CoverRefresher.regenerate(bookID: 1, sourceURL: book, preferredName: nil,
                                                thumbnailsDirURL: thumbnails, extractor: FolderCoverExtractor())
        }
        #expect(throws: CoverRefreshError.noCoverImage) {
            try CoverRefresher.regenerateFromImageData(bookID: 1, imageData: Data("not an image".utf8),
                                                       thumbnailsDirURL: thumbnails)
        }
        #expect(try Data(contentsOf: thumb) == before)
    }

    @Test func regenerateLeavesNoEmptyDirectoryWhenTheDataIsNotAnImage() async throws {
        let (root, book, thumbnails) = try makeUnreadableBook()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: CoverRefreshError.noCoverImage) {
            try await CoverRefresher.regenerate(bookID: 1, sourceURL: book, preferredName: nil,
                                                thumbnailsDirURL: thumbnails, extractor: FolderCoverExtractor())
        }
        #expect(throws: CoverRefreshError.noCoverImage) {
            try CoverRefresher.regenerateFromImageData(bookID: 2, imageData: Data(), thumbnailsDirURL: thumbnails)
        }
        #expect(!FileManager.default.fileExists(atPath: thumbnails.appendingPathComponent("1").path))
        #expect(!FileManager.default.fileExists(atPath: thumbnails.appendingPathComponent("2").path))
    }
}
