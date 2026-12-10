// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import AppCore

@Suite("FolderBookContent")
struct FolderBookContentTests {
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    private func makeLayout() throws -> (base: URL, book: URL, outside: URL) {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("folder_content_\(UUID().uuidString)")
        let book = base.appendingPathComponent("book")
        let other = base.appendingPathComponent("other")
        try fm.createDirectory(at: book, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try png.write(to: book.appendingPathComponent("page01.png"))
        try png.write(to: book.appendingPathComponent("page02.png"))
        let outside = other.appendingPathComponent("outside.png")
        try Data([0x42, 0x42]).write(to: outside)
        return (base, book, outside)
    }

    @Test
    func symlinkOutsideFolderIsNotCounted() async throws {
        let (base, book, outside) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(
            at: book.appendingPathComponent("page03.png"), withDestinationURL: outside)

        let content = FolderBookContent(url: book)
        #expect(try await content.pageCount == 2)
        #expect(await content.pageNames == ["page01.png", "page02.png"])
    }

    @Test
    func entryReplacedAfterListingIsNotRead() async throws {
        let (base, book, outside) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }

        let content = FolderBookContent(url: book)
        #expect(try await content.pageCount == 2)
        #expect(try await content.imageData(at: 1) == png)

        let entry = book.appendingPathComponent("page02.png")
        try FileManager.default.removeItem(at: entry)
        try FileManager.default.createSymbolicLink(at: entry, withDestinationURL: outside)

        await #expect(throws: (any Error).self) {
            _ = try await content.imageData(at: 1)
        }
        #expect(try await content.imageData(at: 0) == png)
    }

    @Test
    func folderBookReachedThroughSymlinkStillReads() async throws {
        let (base, book, _) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: book)

        let content = FolderBookContent(url: alias)
        #expect(try await content.pageCount == 2)
        #expect(try await content.imageData(at: 0) == png)
    }
}
