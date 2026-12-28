// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import AppCore
import LibraryServerAPI
import StackNestL10n
@testable import LibraryServer
@testable import LibraryStore

@Suite("cover-candidates / PUT cover")
struct CoverEditEndpointsTests {
    private func makeApp(_ lib: ServedLibrary, editToken: String? = "W") -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: editToken),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
    }

    /// cover-candidates は 200（pdf-only fixture では画像エントリ無し＝空配列でも 200）。
    @Test func coverCandidatesReturns200() async throws {
        let fixture = try TestLibraryFixture(name: "Cover1", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover-candidates",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                _ = try JSONDecoder().decode(CoverCandidatesDTO.self, from: Data(buffer: response.body))
            }
        }
    }

    /// PUT cover の crop 更新（W）は DB に反映され、thumbnail 再生成不要（extractor 非依存）。
    @Test func putCoverCropUpdatesDB() async throws {
        let fixture = try TestLibraryFixture(name: "Cover2", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        let cropJSON = BookRow.encodeCoverCropRect(CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(string: #"{"setCoverImageName":false,"setCoverCropRect":true,"coverCropRect":\#(jsonString(cropJSON))}"#)
            ) { response in
                #expect(response.status == .ok)
            }
        }
        #expect(try fixture.db.fetchBook(id: bookID)?.coverCropRect != nil)
    }

    /// PUT cover は RW 専用：R は 403。
    @Test func putCoverRequiresWrite() async throws {
        let fixture = try TestLibraryFixture(name: "Cover3", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover",
                method: .put,
                headers: [.authorization: "Bearer R", .contentType: "application/json"],
                body: .init(string: #"{"setCoverImageName":false,"setCoverCropRect":true,"coverCropRect":"{}"}"#)
            ) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    /// cover-candidates は実アーカイブの画像エントリを natural-sort 順で返す（current は未設定なら nil）。
    @Test func coverCandidatesReturnsRealEntries() async throws {
        let fixture = try TestLibraryFixture(name: "Cover4", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover-candidates",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let dto = try JSONDecoder().decode(CoverCandidatesDTO.self, from: Data(buffer: response.body))
                #expect(dto.entries == ["p1.png", "p2.png", "p10.png"])
                #expect(dto.current == nil)
            }
        }
    }

    /// entry-image?name=<entry> は 200 で当該ページの画像バイト（PNG）を返す。
    @Test func entryImageReturnsBytes() async throws {
        let fixture = try TestLibraryFixture(name: "Cover5", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/entry-image?name=p2.png",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                #expect(Data(buffer: response.body).count > 0)
            }
        }
    }

    /// entry-image で存在しないエントリ名は 404。
    @Test func entryImageMissingNameRequired() async throws {
        let fixture = try TestLibraryFixture(name: "Cover6", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/entry-image",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    /// G54-S3e（spec §2.5）: 本のファイルが消えていても、候補は空の 200・項目画像は 404 のまま（振る舞いは変えない。
    /// 失敗は warning に出るようになった＝このテストはその分岐を通す）。
    @Test func missingBookFileKeepsTheResponses() async throws {
        let fixture = try TestLibraryFixture(name: "Cover9", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let path = try #require(try fixture.db.fetchBook(id: bookID)?.path)
        try FileManager.default.removeItem(atPath: path)
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover-candidates",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let dto = try JSONDecoder().decode(CoverCandidatesDTO.self, from: Data(buffer: response.body))
                #expect(dto.entries.isEmpty)
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/entry-image?name=p2.png",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    /// Review Focus 5: ログに出すエラーの要約には、関連値や userInfo に入ったパス・題名を出さない。
    @Test func summaryLeavesOutPathsAndTitles() {
        enum ExtractError: Error { case unreadable(String) }
        let secret = "/Users/someone/書庫/秘密の題名.zip"
        let a = LibraryServerCore.diagnosticSummary(of: ExtractError.unreadable(secret))
        let b = LibraryServerCore.diagnosticSummary(of: NSError(
            domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError, userInfo: [NSFilePathErrorKey: secret]))
        for s in [a, b] {
            #expect(!s.contains("秘密の題名"))
            #expect(!s.contains("/Users/"))
        }
        #expect(a.contains("ExtractError"))
        #expect(b.contains(NSCocoaErrorDomain))
        #expect(b.contains("\(NSFileReadNoSuchFileError)"))
    }

    /// PUT cover の coverImageName 更新（W）は DB に反映され、Thumbnails/<id>/thumbnail.jpg を再生成する。
    @Test func putCoverWithImageNameRegeneratesThumbnail() async throws {
        let fixture = try TestLibraryFixture(name: "Cover7", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "three_pages")
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        let thumb = lib.bundleURL
            .appendingPathComponent("Thumbnails/\(bookID)")
            .appendingPathComponent("thumbnail.jpg")
        #expect(!FileManager.default.fileExists(atPath: thumb.path))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(string: #"{"setCoverImageName":true,"coverImageName":"p10.png","setCoverCropRect":false}"#)
            ) { response in
                #expect(response.status == .ok)
            }
        }
        #expect(try fixture.db.fetchBook(id: bookID)?.coverImageName == "p10.png")
        #expect(FileManager.default.fileExists(atPath: thumb.path))
    }

    /// `page0.jpg` が読める画像、`page1.jpg` が読めないデータのフォルダ本と、今の表紙・切り抜き。
    private func addBookWithUnreadablePage(
        _ fixture: TestLibraryFixture, coverImageName: String?
    ) throws -> (id: Int, thumb: URL, cover: Data, crop: CGRect?) {
        let (id, dir) = try fixture.addFolderBook(imageCount: 2)
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR4nGNo+A8AAgIBgG5WixMAAAAASUVORK5CYII="))
        try png.write(to: dir.appendingPathComponent("page0.jpg"))
        try fixture.addCover(bookID: id)
        if let coverImageName {
            try fixture.db.updateBook(id: id, patch: BookPatch(coverImageName: coverImageName))
        }
        try fixture.db.updateBookCoverCropRect(
            id: id, json: BookRow.encodeCoverCropRect(CGRect(x: 0, y: 0, width: 0.5, height: 1)))
        let crop = try fixture.db.fetchBook(id: id)?.coverCropRect
        let thumb = fixture.bundleURL.appendingPathComponent("Thumbnails/\(id)/thumbnail.jpg")
        return (id, thumb, try Data(contentsOf: thumb), crop)
    }

    /// `beforeMaking` は、サーバが行を読んだ後、表紙を作る前に走る（足した拡張子の一覧を読む所を使う）。
    private func putCover(
        _ lib: ServedLibrary, _ id: Int, _ json: String, beforeMaking: (@Sendable () -> Void)? = nil
    ) async throws -> (status: HTTPResponse.Status, body: String) {
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", userExtensions: { beforeMaking?(); return [:] }),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        return try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(id)/cover", method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(string: json)
            ) { ($0.status, String(buffer: $0.body)) }
        }
    }

    @Test func putCoverWithAnUnreadableImageChangesNothing() async throws {
        let fixture = try TestLibraryFixture(name: "CoverUnreadable", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: "page0.jpg")
        let (status, body) = try await putCover(fixture.servedLibrary(), book.id,
            #"{"setCoverImageName":true,"coverImageName":"page1.jpg","setCoverCropRect":true,"coverCropRect":null}"#)
        #expect(status == .badRequest)
        #expect(body.contains(L10n.text("この画像は読み取れないため、表紙に使えません。今の表紙はそのままです。")))
        let row = try #require(try fixture.db.fetchBook(id: book.id))
        #expect(row.coverImageName == "page0.jpg")
        #expect(row.coverCropRect != nil && row.coverCropRect == book.crop)
        #expect(try Data(contentsOf: book.thumb) == book.cover)
    }

    @Test func putCoverReplacesAnExternalCoverWithAReadableImage() async throws {
        let fixture = try TestLibraryFixture(name: "CoverFromExternal", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: CoverSource.externalSentinel)
        let (status, _) = try await putCover(fixture.servedLibrary(), book.id,
            #"{"setCoverImageName":true,"coverImageName":"page0.jpg"}"#)
        #expect(status == .ok)
        #expect(try fixture.db.fetchBook(id: book.id)?.coverImageName == "page0.jpg")
        #expect(try Data(contentsOf: book.thumb) != book.cover)
    }

    /// 表紙を作っている間に別のクライアントが外部の表紙を入れたら、そちらを残す。
    @Test func choosingAnImageKeepsAnExternalCoverUploadedMeanwhile() async throws {
        let fixture = try TestLibraryFixture(name: "CoverUploadRace", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: nil)
        let row = try #require(try fixture.db.fetchBook(id: book.id))
        let outcome = try await LibraryServerCore.chooseCoverImage(
            "page0.jpg", for: row, bundleURL: fixture.bundleURL, db: fixture.db,
            simulateRaceBeforeSave: {
                try? fixture.db.updateBook(id: book.id, patch: BookPatch(coverImageName: CoverSource.externalSentinel))
            })
        #expect(outcome == .skippedExternal)
        #expect(CoverSource.isExternal(try fixture.db.fetchBook(id: book.id)?.coverImageName))
        #expect(try Data(contentsOf: book.thumb) == book.cover)
    }

    /// 始めから外部の表紙の本で、表紙を作っている間に外部の表紙が入れ直されたら、新しい方を残す。
    @Test func choosingAnImageKeepsAnExternalCoverReplacedMeanwhile() async throws {
        let fixture = try TestLibraryFixture(name: "CoverReplaceRace", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: CoverSource.externalSentinel)
        let row = try #require(try fixture.db.fetchBook(id: book.id))
        // Same size as before, so the size alone can't tell them apart.
        let uploaded = Data(repeating: 0xEE, count: book.cover.count)
        let outcome = try await LibraryServerCore.chooseCoverImage(
            "page0.jpg", for: row, bundleURL: fixture.bundleURL, db: fixture.db,
            simulateRaceBeforeSave: { try? uploaded.write(to: book.thumb, options: .atomic) })
        #expect(outcome == .skippedExternal)
        #expect(try fixture.db.fetchBook(id: book.id)?.coverImageName == CoverSource.externalSentinel)
        #expect(try Data(contentsOf: book.thumb) == uploaded)
    }

    /// 外部の表紙を残したときは、選んだ画像のための切り抜きを書かない（画像を選ぶ・自動に戻すの両方）。
    @Test(arguments: [#""page0.jpg""#, "null"])
    func putCoverLeavesTheCropWhenItKeepsAnExternalCover(name: String) async throws {
        let fixture = try TestLibraryFixture(name: "CoverSkipCrop", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: nil)
        let db = fixture.db
        let (status, body) = try await putCover(
            fixture.servedLibrary(), book.id,
            #"{"setCoverImageName":true,"coverImageName":\#(name),"setCoverCropRect":true,"coverCropRect":null}"#,
            beforeMaking: {
                try? db.updateBook(id: book.id, patch: BookPatch(coverImageName: CoverSource.externalSentinel))
            })
        #expect(status == .ok)
        #expect(body.contains(CoverSource.externalSentinel))
        let row = try #require(try fixture.db.fetchBook(id: book.id))
        #expect(CoverSource.isExternal(row.coverImageName))
        #expect(row.coverCropRect != nil && row.coverCropRect == book.crop)
        #expect(try Data(contentsOf: book.thumb) == book.cover)
    }

    /// 表紙のファイルを書けなければ、名前・切り抜き・表紙のどれも変えない。
    @Test(arguments: [nil, "page1.jpg", CoverSource.externalSentinel])
    func putCoverChangesNothingWhenTheCoverCannotBeWritten(before: String?) async throws {
        let fixture = try TestLibraryFixture(name: "CoverReadOnly", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: before)
        let dir = book.thumb.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir) }
        let (status, _) = try await putCover(fixture.servedLibrary(), book.id,
            #"{"setCoverImageName":true,"coverImageName":"page0.jpg","setCoverCropRect":true,"coverCropRect":null}"#)
        #expect(status == .internalServerError)
        let row = try #require(try fixture.db.fetchBook(id: book.id))
        #expect(row.coverImageName == before)
        #expect(row.coverCropRect != nil && row.coverCropRect == book.crop)
        #expect(try Data(contentsOf: book.thumb) == book.cover)
    }

    /// 自動の表紙を作れなければ、名前・切り抜き・表紙のどれも変えない。
    @Test(arguments: ["page0.jpg", CoverSource.externalSentinel])
    func returningToAutomaticChangesNothingWhenTheImageIsUnreadable(before: String) async throws {
        let fixture = try TestLibraryFixture(name: "CoverAutoUnreadable", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: before)
        let path = try #require(try fixture.db.fetchBook(id: book.id)?.path)
        try Data("not an image".utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent("page0.jpg"))
        let (status, body) = try await putCover(fixture.servedLibrary(), book.id,
            #"{"setCoverImageName":true,"coverImageName":null,"setCoverCropRect":true,"coverCropRect":null}"#)
        #expect(status == .badRequest)
        #expect(body.contains(L10n.text("自動で選んだ画像を読み取れないため、表紙に使えません。今の表紙はそのままです。")))
        let row = try #require(try fixture.db.fetchBook(id: book.id))
        #expect(row.coverImageName == before)
        #expect(row.coverCropRect != nil && row.coverCropRect == book.crop)
        #expect(try Data(contentsOf: book.thumb) == book.cover)
    }

    @Test func putCoverReturnsAnExternalCoverToAutomatic() async throws {
        let fixture = try TestLibraryFixture(name: "CoverToAuto", bookCount: 0)
        defer { fixture.cleanup() }
        let book = try addBookWithUnreadablePage(fixture, coverImageName: CoverSource.externalSentinel)
        let (status, _) = try await putCover(fixture.servedLibrary(), book.id,
            #"{"setCoverImageName":true,"coverImageName":null}"#)
        #expect(status == .ok)
        #expect(try fixture.db.fetchBook(id: book.id)?.coverImageName == nil)
        #expect(try Data(contentsOf: book.thumb) != book.cover)
    }

    /// JSON 文字列値をエスケープして埋め込む（cropJSON は JSON 文字列）。
    private func jsonString(_ s: String) -> String {
        let data = try! JSONEncoder().encode(s)
        return String(decoding: data, as: UTF8.self)
    }
}
