// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import LibraryStore
import StackroomFormat

@Suite("OpenMode safety contract")
struct OpenModeTests {
    @Test("createOrFail throws when file exists")
    func createOrFailThrowsOnExisting() throws {
        let url = URL(fileURLWithPath: "/tmp/openmode-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let db1 = try Database.openFile(at: url, mode: .createOrFail)
        db1.close()

        #expect(throws: ImportError.dbExistsWithoutForce(url)) {
            _ = try Database.openFile(at: url, mode: .createOrFail)
        }
    }

    @Test("createOrReplace deletes existing file and creates fresh")
    func createOrReplaceWipes() throws {
        let url = URL(fileURLWithPath: "/tmp/openmode-replace-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let db1 = try Database.openFile(at: url, mode: .createOrFail)
        try db1.migrate()
        db1.close()
        let exists1 = FileManager.default.fileExists(atPath: url.path)
        #expect(exists1)

        let db2 = try Database.openFile(at: url, mode: .createOrReplace)
        db2.close()
        let exists2 = FileManager.default.fileExists(atPath: url.path)
        #expect(exists2)  // file recreated
    }

    @Test("createOrFail succeeds when file does not exist")
    func createOrFailNewFile() throws {
        let url = URL(fileURLWithPath: "/tmp/openmode-new-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let db = try Database.openFile(at: url, mode: .createOrFail)
        #expect(db.isOpen)
        db.close()
    }

    @Test("openExisting opens an existing DB")
    func openExistingOpensExistingDB() throws {
        let url = URL(fileURLWithPath: "/tmp/openexisting-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let setup = try Database.openFile(at: url, mode: .createOrFail)
        try setup.migrate()
        setup.close()

        let db = try Database.openExisting(at: url)
        #expect(db.isOpen)
        let cols = try db.fetchImportMetaColumnNames()
        #expect(cols.contains("schema_version"))
        db.close()
    }

    @Test("openExisting throws when file does not exist")
    func openExistingThrowsWhenMissing() throws {
        let url = URL(fileURLWithPath: "/tmp/openexisting-missing-\(UUID().uuidString).sqlite")
        // file does NOT exist
        #expect(throws: ImportError.dbNotFound(url)) {
            _ = try Database.openExisting(at: url)
        }
    }

    /// G76 final review: `bench --db` opens the library read-only. The regex functions are still registered
    /// (same `makeConfiguration`), and any write fails without touching the file.
    @Test("openExisting readOnly searches with regex but refuses writes")
    func openExistingReadOnly() throws {
        let url = URL(fileURLWithPath: "/tmp/openexisting-ro-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let setup = try Database.openFile(at: url, mode: .createOrFail)
        try setup.migrate()
        try setup.insertBook(BookRow(
            id: 1, title: "Dune", author: nil, genre: nil, path: "/a/Dune.zip",
            dateAdded: Date(), playDate: nil, bookType: 0, fileType: 0, pages: nil,
            rating: 0, unseen: false, keywordA: nil, keywordB: nil,
            keywordC: nil, neta: nil, memo: nil, series: nil))
        setup.close()
        let before = try Data(contentsOf: url)

        let db = try Database.openExisting(at: url, readOnly: true)
        defer { db.close() }
        #expect(try db.searchBooks(query: "/^du/", sidebarScope: .library).map(\.id) == [1])
        #expect(try db.searchBooks(query: "filename:/\\.zip$/", sidebarScope: .library).map(\.id) == [1])
        #expect(throws: (any Error).self) { try db.updateBookTitle(id: 1, newTitle: "X") }
        #expect(try Data(contentsOf: url) == before)
    }
}
