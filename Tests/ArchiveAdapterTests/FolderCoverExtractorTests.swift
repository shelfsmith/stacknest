// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import ArchiveAdapter

@Suite("FolderCoverExtractor")
struct FolderCoverExtractorTests {

    private func makeFolder(_ name: String, files: [(String, Data)]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folder_cover_\(UUID().uuidString)")
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (fname, data) in files {
            try data.write(to: dir.appendingPathComponent(fname))
        }
        return dir
    }

    @Test
    func extractsFirstImage() async throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])  // PNG signature only
        let folder = try makeFolder("a", files: [
            ("readme.txt", Data("hi".utf8)),
            ("page01.png", pngData),
            ("page02.png", pngData)
        ])
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        let data = try await extractor.extractCoverImage(from: folder)
        #expect(data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    }

    @Test
    func extractsByLexicographicOrder() async throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        // Even though listed second, page01 should win lexicographically
        let folder = try makeFolder("b", files: [
            ("page99.png", Data([0x99])),
            ("page01.png", pngData)
        ])
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        let data = try await extractor.extractCoverImage(from: folder)
        #expect(data == pngData)
    }

    @Test
    func emptyFolderThrows() async throws {
        let folder = try makeFolder("empty", files: [])
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        await #expect(throws: ArchiveAdapterError.self) {
            _ = try await extractor.extractCoverImage(from: folder)
        }
    }

    @Test
    func skipsSubdirectories() async throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let folder = try makeFolder("c", files: [
            ("readme.txt", Data("hi".utf8))
        ])
        // Add a subdirectory containing an image — should NOT be picked
        let sub = folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try pngData.write(to: sub.appendingPathComponent("page01.png"))
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        await #expect(throws: ArchiveAdapterError.self) {
            _ = try await extractor.extractCoverImage(from: folder)
        }
    }

    @Test
    func countsImageEntries() async throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let folder = try makeFolder("count_test", files: [
            ("readme.txt", Data("hi".utf8)),
            ("page01.png", pngData),
            ("page02.png", pngData),
            ("page03.jpg", pngData),
        ])
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        let result = try await extractor.countImageEntries(in: folder)
        #expect(result.count == 3)
        #expect(result.truncated == false)
    }

    @Test
    func countExcludesSubdirectoryImages() async throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let folder = try makeFolder("count_subdir", files: [
            ("page01.png", pngData),
        ])
        // Subdirectory image should not be counted
        let sub = folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try pngData.write(to: sub.appendingPathComponent("page02.png"))
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        let result = try await extractor.countImageEntries(in: folder)
        #expect(result.count == 1)
        #expect(result.truncated == false)
    }

    // MARK: - Phase 2.6b-2 T-C: heic/heif/tiff/tif/avif は画像として認識されること

    @Test
    func folderWithOnlyHeicYieldsAtLeastOneImageFile() async throws {
        // .heic ファイルのみを含むフォルダで countImageEntries >= 1 になることを確認する
        let heicData = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70])  // ftyp box header (placeholder)
        let folder = try makeFolder("heic_only", files: [
            ("cover.heic", heicData),
            ("readme.txt", Data("hi".utf8))
        ])
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        let result = try await extractor.countImageEntries(in: folder)
        #expect(result.count >= 1, "フォルダに .heic ファイルが 1 枚あれば imageFiles >= 1 であること (T-C)")
        #expect(result.truncated == false)
    }

    @Test
    func folderWithHeifTiffAvifYieldsCorrectCount() async throws {
        let dummy = Data([0x00, 0x01, 0x02, 0x03])
        let folder = try makeFolder("multi_ext", files: [
            ("a.heif",  dummy),
            ("b.tiff",  dummy),
            ("c.tif",   dummy),
            ("d.avif",  dummy),
            ("e.txt",   Data("hi".utf8)),
        ])
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let extractor = FolderCoverExtractor()
        let result = try await extractor.countImageEntries(in: folder)
        #expect(result.count == 4, "heif/tiff/tif/avif はすべて画像として認識されること (T-C)")
        #expect(result.truncated == false)
    }
}

@Suite("FolderCoverExtractor entry links")
struct FolderCoverExtractorEntryLinkTests {
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    /// A temporary base holding `book/` (with `page01.png`) and `other/outside.png`.
    private func makeLayout() throws -> (base: URL, book: URL, outside: URL) {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("folder_links_\(UUID().uuidString)")
        let book = base.appendingPathComponent("book")
        let other = base.appendingPathComponent("other")
        try fm.createDirectory(at: book, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try png.write(to: book.appendingPathComponent("page01.png"))
        let outside = other.appendingPathComponent("outside.png")
        try Data([0x42, 0x42]).write(to: outside)
        return (base, book, outside)
    }

    @Test
    func symlinkOutsideFolderIsSkipped() async throws {
        let (base, book, outside) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(
            at: book.appendingPathComponent("page02.png"), withDestinationURL: outside)

        let extractor = FolderCoverExtractor()
        let listing = try await extractor.listImageEntries(in: book)
        #expect(listing.names == ["page01.png"])
        let count = try await extractor.countImageEntries(in: book)
        #expect(count.count == 1)
        // Asking for the outside entry by name falls back to the first contained entry.
        let data = try await extractor.extractCoverImage(from: book, preferredName: "page02.png")
        #expect(data == png)
    }

    @Test
    func symlinkInsideFolderIsKept() async throws {
        let (base, book, _) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        let sub = book.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data([0x43]).write(to: sub.appendingPathComponent("inner.png"))
        try FileManager.default.createSymbolicLink(
            atPath: book.appendingPathComponent("page02.png").path, withDestinationPath: "sub/inner.png")

        let extractor = FolderCoverExtractor()
        let listing = try await extractor.listImageEntries(in: book)
        #expect(listing.names == ["page01.png", "page02.png"])
        let data = try await extractor.extractCoverImage(from: book, preferredName: "page02.png")
        #expect(data == Data([0x43]))
    }

    @Test
    func folderBookReachedThroughSymlinkStillLists() async throws {
        let (base, book, _) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: book)

        let extractor = FolderCoverExtractor()
        let listing = try await extractor.listImageEntries(in: alias)
        #expect(listing.names == ["page01.png"])
        let data = try await extractor.extractCoverImage(from: alias)
        #expect(data == png)
    }

    @Test
    func entryContainmentFollowsResolvedLocation() throws {
        let (base, book, outside) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        let link = book.appendingPathComponent("page02.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let resolvedBook = try #require(FolderCoverExtractor.resolvedLocation(book))

        #expect(FolderCoverExtractor.isContained(book.appendingPathComponent("page01.png"), in: resolvedBook))
        #expect(!FolderCoverExtractor.isContained(link, in: resolvedBook))
        #expect(!FolderCoverExtractor.isContained(book.appendingPathComponent("missing.png"), in: resolvedBook))
    }
    @Test
    func linkToNonImageInsideFolderIsNotListed() async throws {
        let (base, book, _) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        let sub = book.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data([0x44]).write(to: sub.appendingPathComponent("anything.dat"))
        try FileManager.default.createSymbolicLink(
            atPath: book.appendingPathComponent("a.png").path, withDestinationPath: "sub/anything.dat")

        let extractor = FolderCoverExtractor()
        let listing = try await extractor.listImageEntries(in: book)
        #expect(listing.names == ["page01.png"])
        #expect(throws: (any Error).self) {
            _ = try FolderCoverExtractor.readEntry(named: "a.png", in: book)
        }
    }

    @Test
    func pdfLinkOutsideFolderIsNotRead() async throws {
        let (base, book, _) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        let outsidePDF = base.appendingPathComponent("other/any.pdf")
        try Data("%PDF-outside".utf8).write(to: outsidePDF)
        try FileManager.default.createSymbolicLink(
            at: book.appendingPathComponent("x.pdf"), withDestinationURL: outsidePDF)

        let extractor = FolderCoverExtractor()
        let data = try await extractor.extractFirstPDFData(in: book)
        #expect(data == nil)
    }

    @Test
    func pdfInsideFolderIsRead() async throws {
        let (base, book, _) = try makeLayout()
        defer { try? FileManager.default.removeItem(at: base) }
        let pdf = Data("%PDF-inside".utf8)
        try pdf.write(to: book.appendingPathComponent("doc.pdf"))

        let extractor = FolderCoverExtractor()
        let data = try await extractor.extractFirstPDFData(in: book)
        #expect(data == pdf)
    }
}
