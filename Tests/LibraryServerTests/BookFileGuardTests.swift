// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
@testable import LibraryServer

/// 保存された本のパスの分類（`BookFileGuard`）: パスの解き方・ライブラリのパッケージの中か・本として読めるか。
@Suite("BookFileGuard")
struct BookFileGuardTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bfg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// `/usr/bin/zip` で画像の名前のエントリを持つ zip を作り、`name` に置く（拡張子なしの名前も可）。
    private static func makeZip(entries: [String], in directory: URL, named name: String) throws -> URL {
        let source = directory.appendingPathComponent("src-\(UUID().uuidString)")
        for entry in entries {
            let file = source.appendingPathComponent(entry)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("png:\(entry)".utf8).write(to: file)
        }
        // zip appends ".zip" to names without an extension, so build under a .zip name and move.
        let built = directory.appendingPathComponent("build-\(UUID().uuidString).zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = source
        process.arguments = ["-q", "-r", built.path] + entries
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        try FileManager.default.removeItem(at: source)
        let target = directory.appendingPathComponent(name)
        try FileManager.default.moveItem(at: built, to: target)
        try #require(FileManager.default.fileExists(atPath: target.path))
        return target
    }

    @Test func resolvedOfNonexistentPathUnderSymlinkedTmp() throws {
        let id = UUID().uuidString
        // /tmp is a link to /private/tmp; the path below does not exist yet.
        let missing = try #require(BookFileGuard.resolved("/tmp/\(id)/a/b.zip"))
        #expect(missing.path == "/private/tmp/\(id)/a/b.zip")
        #expect(BookFileGuard.resolved("/private/tmp/\(id)/a/b.zip")?.path == "/private/tmp/\(id)/a/b.zip")

        let base = URL(fileURLWithPath: "/tmp/\(id)")
        defer { try? FileManager.default.removeItem(atPath: "/private/tmp/\(id)") }
        try FileManager.default.createDirectory(at: base.appendingPathComponent("real"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: "/tmp/\(id)/link", withDestinationPath: "/tmp/\(id)/real")

        // An existing path and a missing path under the same parent share one spelling.
        #expect(BookFileGuard.resolved("/tmp/\(id)/real")?.path == "/private/tmp/\(id)/real")
        // A link followed by a missing leaf resolves to the link target.
        #expect(BookFileGuard.resolved("/tmp/\(id)/link/new.zip")?.path == "/private/tmp/\(id)/real/new.zip")
        // Links are resolved before parent references.
        #expect(BookFileGuard.resolved("/tmp/\(id)/link/../x")?.path == "/private/tmp/\(id)/x")
    }

    @Test func resolvedFollowsLinksAfterParentReferenceInMissingPart() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Lib.stacknest/Thumbnails"), withIntermediateDirectories: true)
        try Data("jpg".utf8).write(to: tmp.appendingPathComponent("Lib.stacknest/Thumbnails/t.jpg"))
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("books"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: tmp.appendingPathComponent("books/link").path,
                                                   withDestinationPath: tmp.appendingPathComponent("Lib.stacknest").path)

        let input = tmp.path + "/books/missing/../link/Thumbnails/t.jpg"
        let result = try #require(BookFileGuard.resolved(input))
        let expected = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("Lib.stacknest/Thumbnails/t.jpg").path))
        #expect(result == expected)
        #expect(BookFileGuard.isInsideLibraryPackage(result, servedBundles: []))
    }

    @Test func resolvedIsIdempotent() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("real"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: tmp.appendingPathComponent("link").path,
                                                   withDestinationPath: tmp.appendingPathComponent("real").path)
        let inputs = [
            tmp.path + "/link/a.zip",
            tmp.path + "/missing/../link/x/y.zip",
            tmp.path + "/real/./../link/../real",
            "/tmp/\(UUID().uuidString)/a/../b.zip",
        ]
        for input in inputs {
            let once = try #require(BookFileGuard.resolved(input))
            #expect(BookFileGuard.resolved(once.path) == once, "\(input)")
        }
    }

    @Test func resolvedRejectsRelativeAndEmptyPaths() {
        #expect(BookFileGuard.resolved("") == nil)
        #expect(BookFileGuard.resolved("a/b.zip") == nil)
        #expect(BookFileGuard.resolved("./a.zip") == nil)
    }

    @Test func packageDetectedByExtensionCaseInsensitively() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Lib.STACKNEST"), withIntermediateDirectories: true)
        let sqlite = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("Lib.STACKNEST/library.sqlite").path))
        #expect(BookFileGuard.isInsideLibraryPackage(sqlite, servedBundles: []))
        let thumb = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("Lib.stacknest/Thumbnails/1/thumbnail.jpg").path))
        #expect(BookFileGuard.isInsideLibraryPackage(thumb, servedBundles: []))
        let zip = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("Comics/a.zip").path))
        #expect(!BookFileGuard.isInsideLibraryPackage(zip, servedBundles: []))
    }

    @Test func packageDetectedForServedBundleUnderDifferentSpelling() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("x/mylib.stacknest"), withIntermediateDirectories: true)
        let bundle = tmp.appendingPathComponent("x/MyLib.stacknest")
        let target = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("X/mylib.stacknest/library.sqlite").path))
        #expect(BookFileGuard.isInsideLibraryPackage(target, servedBundles: [bundle]))

        // A served bundle without the package extension is matched by its components.
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("x/mylib"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("x/MyLibrary"), withIntermediateDirectories: true)
        let plainBundle = tmp.appendingPathComponent("x/MyLib")
        let inside = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("X/mylib/library.sqlite").path))
        #expect(BookFileGuard.isInsideLibraryPackage(inside, servedBundles: [plainBundle]))
        #expect(BookFileGuard.isInsideLibraryPackage(
            try #require(BookFileGuard.resolved(tmp.appendingPathComponent("x/mylib").path)), servedBundles: [plainBundle]))
        let sibling = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("x/MyLibrary/a.zip").path))
        #expect(!BookFileGuard.isInsideLibraryPackage(sibling, servedBundles: [plainBundle]))
    }

    @Test func packageDetectedWithDecomposedUnicode() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let nfc = "ライブラリ.stacknest"
        let nfd = nfc.decomposedStringWithCanonicalMapping
        #expect(nfc != nfd || nfc.unicodeScalars.count != nfd.unicodeScalars.count)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(nfc), withIntermediateDirectories: true)
        let target = try #require(BookFileGuard.resolved(tmp.path + "/" + nfd + "/library.sqlite"))
        #expect(BookFileGuard.isInsideLibraryPackage(target, servedBundles: []))

        // A served bundle spelled in NFC matches a target spelled in NFD.
        let plainNFC = "ライブラリ"
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(plainNFC), withIntermediateDirectories: true)
        let plainTarget = try #require(BookFileGuard.resolved(
            tmp.path + "/" + plainNFC.decomposedStringWithCanonicalMapping + "/library.sqlite"))
        #expect(BookFileGuard.isInsideLibraryPackage(plainTarget, servedBundles: [tmp.appendingPathComponent(plainNFC)]))
    }

    @Test func foldedAppliesNFCAndLowercase() {
        #expect(BookFileGuard.folded("ライブラリ.STACKNEST".decomposedStringWithCanonicalMapping) == "ライブラリ.stacknest")
    }

    @Test func readableBookAcceptsKnownAndArchiveWithoutExtension() async throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let none: UserExtensionMap = [:]

        let cbz = try Self.makeZip(entries: ["1.png"], in: tmp, named: "a.cbz")
        #expect(await BookFileGuard.isReadableBook(try #require(BookFileGuard.resolved(cbz.path)), userExtensions: none))

        let bare = try Self.makeZip(entries: ["1.png"], in: tmp, named: "noext")
        #expect(await BookFileGuard.isReadableBook(try #require(BookFileGuard.resolved(bare.path)), userExtensions: none))

        let text = tmp.appendingPathComponent("notes")
        try Data("plain text".utf8).write(to: text)
        #expect(!(await BookFileGuard.isReadableBook(try #require(BookFileGuard.resolved(text.path)), userExtensions: none)))

        let plist = tmp.appendingPathComponent("x.plist")
        try Data("<plist/>".utf8).write(to: plist)
        #expect(!(await BookFileGuard.isReadableBook(try #require(BookFileGuard.resolved(plist.path)), userExtensions: none)))

        let dir = tmp.appendingPathComponent("dir")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("png".utf8).write(to: dir.appendingPathComponent("1.png"))
        #expect(!(await BookFileGuard.isReadableBook(try #require(BookFileGuard.resolved(dir.path)), userExtensions: none)))

        let missing = tmp.appendingPathComponent("missing.zip")
        #expect(!(await BookFileGuard.isReadableBook(try #require(BookFileGuard.resolved(missing.path)), userExtensions: none)))
    }

    @Test func folderBookRequiresDirectImage() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let withImage = tmp.appendingPathComponent("withImage")
        try FileManager.default.createDirectory(at: withImage, withIntermediateDirectories: true)
        try Data("png".utf8).write(to: withImage.appendingPathComponent("01.PNG"))
        #expect(BookFileGuard.isFolderBook(try #require(BookFileGuard.resolved(withImage.path))))

        let empty = tmp.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(!BookFileGuard.isFolderBook(try #require(BookFileGuard.resolved(empty.path))))

        // Images only in a subdirectory do not count.
        let nested = tmp.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("png".utf8).write(to: nested.appendingPathComponent("sub/1.png"))
        #expect(!BookFileGuard.isFolderBook(try #require(BookFileGuard.resolved(nested.path))))

        // A linked image counts when its target is an image inside the same folder.
        let linkedInside = tmp.appendingPathComponent("linkedInside")
        try FileManager.default.createDirectory(at: linkedInside.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("png".utf8).write(to: linkedInside.appendingPathComponent("sub/real.png"))
        try FileManager.default.createSymbolicLink(atPath: linkedInside.appendingPathComponent("01.png").path,
                                                   withDestinationPath: linkedInside.appendingPathComponent("sub/real.png").path)
        #expect(BookFileGuard.isFolderBook(try #require(BookFileGuard.resolved(linkedInside.path))))

        // A linked image whose target lies outside the folder does not count.
        let outsideImage = tmp.appendingPathComponent("outside.png")
        try Data("png".utf8).write(to: outsideImage)
        let linkedOutside = tmp.appendingPathComponent("linkedOutside")
        try FileManager.default.createDirectory(at: linkedOutside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkedOutside.appendingPathComponent("01.png").path,
                                                   withDestinationPath: outsideImage.path)
        #expect(!BookFileGuard.isFolderBook(try #require(BookFileGuard.resolved(linkedOutside.path))))

        // A file is not a folder book.
        let file = tmp.appendingPathComponent("1.png")
        try Data("png".utf8).write(to: file)
        #expect(!BookFileGuard.isFolderBook(try #require(BookFileGuard.resolved(file.path))))
    }

    @Test func folderThatCannotBeReadInFullIsNotAcceptableForTheTrash() throws {
        let tmp = try Self.makeTempDir()
        let closed = tmp.appendingPathComponent("book/a/closed")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path)
            try? FileManager.default.removeItem(at: tmp)
        }
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
        try Data("png".utf8).write(to: tmp.appendingPathComponent("book/z.png"))
        let target = try #require(BookFileGuard.resolved(tmp.appendingPathComponent("book").path))
        func acceptable() -> Bool {
            BookFileGuard.trashIsAcceptable(target, watchedFolders: [], otherBookPaths: [], servedBundles: [])
        }
        #expect(acceptable())

        // What an unreadable folder holds is unknown, so the whole folder stays where it is.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
        #expect(!acceptable())

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path)
        #expect(acceptable())
        try FileManager.default.createDirectory(at: closed.appendingPathComponent("L.stacknest"), withIntermediateDirectories: true)
        #expect(!acceptable())
    }
}
