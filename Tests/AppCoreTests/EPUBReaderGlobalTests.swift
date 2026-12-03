// SPDX-License-Identifier: MIT
import Testing
import Foundation
import LibraryStore
import EPUBAdapter
@testable import AppCore

/// `EPUBAdapter.reader` はプロセス全体のグローバル。これを差し替えるテストは
/// **必ずこの親 suite の中**に置く（.serialized が入れ子に伝播して直列になる）。
/// 別ファイル・別 suite に置くと並列実行で競合する（G48-1 Task 3 修正ラウンド 1 で実際に起きた）。
@Suite("EPUBAdapter.reader を差し替えるテスト", .serialized)
struct EPUBReaderGlobalTests {
    struct StubReader: EPUBReading {
        let cover: Data?
        var direction: EPUBReadingDirection = .unknown
        var imageBook: (any EPUBImageBookReading)? = nil
        func open(url: URL) async throws -> EPUBBookInfo {
            EPUBBookInfo(title: "t", author: nil, language: nil, readingDirection: direction)
        }
        func coverImageData(url: URL, maxPixelSize: Int) async throws -> Data? { cover }
        func openImageBook(url: URL) async throws -> (any EPUBImageBookReading)? { imageBook }
    }

    final class FakeImageBook: EPUBImageBookReading, @unchecked Sendable {
        let pageCount: Int = 2
        let readingDirection: EPUBReadingDirection = .rtl
        let spreads: [EPUBPageSpread] = [.none, .none]
        func imageData(at index: Int) async throws -> Data { Data([UInt8(index)]) }
    }

    /// `EPUBImageBookContent(lazyURL:)` は初回アクセスまで `EPUBAdapter.reader` を見ないので、
    /// グローバルを差し替える必要がありこの親 suite に置く。
    @Suite("EPUBImageBookContent(lazyURL:)")
    struct LazyImageBookContent {
        private func tmpEPUB() throws -> URL {
            let u = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lz-\(UUID().uuidString).epub")
            try Data("zz".utf8).write(to: u)
            return u
        }

        @Test("openImageBook が nil を返すと BookContentError.unsupported(.text)")
        func nilHandleThrows() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = StubReader(cover: nil, imageBook: nil)
            let content = EPUBImageBookContent(lazyURL: try tmpEPUB())
            await #expect(throws: BookContentError.unsupported(.text)) {
                _ = try await content.pageCount
            }
        }

        @Test("未登録でも BookContentError.unsupported(.text)")
        func unregisteredThrows() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = nil
            let content = EPUBImageBookContent(lazyURL: try tmpEPUB())
            await #expect(throws: BookContentError.unsupported(.text)) {
                _ = try await content.pageCount
            }
        }

        @Test("handle が返れば通る")
        func handleSucceeds() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = StubReader(cover: nil, imageBook: FakeImageBook())
            let content = EPUBImageBookContent(lazyURL: try tmpEPUB())
            let count = try await content.pageCount
            #expect(count == 2)
        }

        /// `openImageBook` の呼び出し回数を数える（負のキャッシュ・同時アクセスの重複防止を確かめるため）。
        private final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() -> Int {
                lock.lock(); defer { lock.unlock() }
                value += 1
                return value
            }
            var count: Int {
                lock.lock(); defer { lock.unlock() }
                return value
            }
        }

        private struct CountingStubReader: EPUBReading {
            let counter: CallCounter
            let imageBook: (any EPUBImageBookReading)?
            func open(url: URL) async throws -> EPUBBookInfo {
                EPUBBookInfo(title: "t", author: nil, language: nil, readingDirection: .unknown)
            }
            func coverImageData(url: URL, maxPixelSize: Int) async throws -> Data? { nil }
            func openImageBook(url: URL) async throws -> (any EPUBImageBookReading)? {
                _ = counter.increment()
                return imageBook
            }
        }

        /// 最終レビュー Important #2: nil（画像本でない）は `.notImageBook` として記憶され、
        /// 2 回目以降はファイルに触れず（= reader を呼ばず）に throw する。
        @Test("nil handle は notImageBook として記憶され、2 回目は reader を呼び直さない")
        func nilHandleIsCachedAndNotRetried() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            let counter = CallCounter()
            EPUBAdapter.reader = CountingStubReader(counter: counter, imageBook: nil)
            let content = EPUBImageBookContent(lazyURL: try tmpEPUB())

            await #expect(throws: BookContentError.unsupported(.text)) {
                _ = try await content.pageCount
            }
            await #expect(throws: BookContentError.unsupported(.text)) {
                _ = try await content.pageCount
            }
            #expect(counter.count == 1)
        }

        /// 最終レビュー Important #2: 同時に複数箇所から初回アクセスしても `openImageBook` は 1 回だけ。
        @Test("4 並列の初回アクセスでも openImageBook は 1 回しか呼ばれない")
        func concurrentFirstAccessOpensOnce() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            let counter = CallCounter()
            EPUBAdapter.reader = CountingStubReader(counter: counter, imageBook: FakeImageBook())
            let content = EPUBImageBookContent(lazyURL: try tmpEPUB())

            async let a = content.pageCount
            async let b = content.pageCount
            async let c = content.pageCount
            async let d = content.pageCount
            let counts = try await [a, b, c, d]

            #expect(counts.allSatisfy { $0 == 2 })
            #expect(counter.count == 1)
        }
    }

    /// `CoverRefresher` が EPUB を `EPUBAdapter.reader` に回すことを、Washi に触れずに確かめる。
    @Suite("CoverRefresher の EPUB 分岐")
    struct CoverRefresherEPUB {
        private func tmpEPUB() throws -> URL {
            let u = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("x-\(UUID().uuidString).epub")
            try Data("zz".utf8).write(to: u)
            return u
        }

        @Test("登録された reader の表紙をそのまま返す")
        func usesRegisteredReader() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = StubReader(cover: Data([0xFF, 0xD8, 0x01]))
            let data = try await CoverRefresher.extractCoverData(sourceURL: try tmpEPUB(), preferredName: nil)
            #expect(data == Data([0xFF, 0xD8, 0x01]))
        }

        @Test("表紙の無い EPUB は noCoverImage（reader は読めているので unsupportedFormat とは区別）")
        func noCoverImage() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = StubReader(cover: nil)
            await #expect(throws: CoverRefreshError.noCoverImage) {
                _ = try await CoverRefresher.extractCoverData(sourceURL: try tmpEPUB(), preferredName: nil)
            }
        }

        @Test("未登録でもクラッシュせず unsupportedFormat")
        func unregisteredIsSafe() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = nil
            await #expect(throws: CoverRefreshError.unsupportedFormat) {
                _ = try await CoverRefresher.extractCoverData(sourceURL: try tmpEPUB(), preferredName: nil)
            }
        }

        /// `.epub` を zip として書き出す（`tmpEPUB()` の "zz" ダミーと違い、実際に
        /// `ArchiveAdapter.coverExtractor(for:)`/`LibarchiveCoverExtractor` で開ける中身を持つ）。
        /// `DamagedZipFixture.makeStoredZip` は `Tests/ArchiveAdapterTests` の同名ヘルパの意図的な
        /// 複製（同ファイルのコメント参照）。
        private func tmpEPUBWithEntries(_ entries: [(String, Data)]) throws -> URL {
            let u = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("pref-\(UUID().uuidString).epub")
            try DamagedZipFixture.makeStoredZip(entries).write(to: u)
            return u
        }

        // G54-S4 修正ラウンド1: 「表紙を編集」で選んだ EPUB 内のエントリ（preferredName）が
        // 実際に尊重されることをここで確認する（直すまでは reader の既定表紙が常に返っていた）。
        @Test("preferredName で選んだ EPUB 内エントリの画像が返る（reader の既定表紙に落ちない）")
        func preferredEntryIsRespected() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            let readerCover = Data([0xFF, 0xD8, 0x00])   // reader の既定表紙 — 選ばれてはいけない
            EPUBAdapter.reader = StubReader(cover: readerCover)

            let page01 = Data([0x01, 0x02, 0x03])
            let page02 = Data([0x04, 0x05, 0x06])        // preferredName で明示的に選ぶ方
            let url = try tmpEPUBWithEntries([("page01.png", page01), ("page02.png", page02)])
            defer { try? FileManager.default.removeItem(at: url) }

            let data = try await CoverRefresher.extractCoverData(sourceURL: url, preferredName: "page02.png")
            #expect(data == page02)
        }

        // 実在確認を挟まないと、名前が古くなった EPUB で natural sort 先頭（page01）に
        // 黙って落ちてしまう（LibarchiveCoverExtractor.swift:32-37）。それは改悪なので、
        // reader の既定表紙に落ちることを確認する。
        @Test("実在しないエントリ名を渡すと reader の既定表紙に落ちる（アーカイブ先頭ではない）")
        func missingEntryFallsBackToReaderCover() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            let readerCover = Data([0xFF, 0xD8, 0x09])
            EPUBAdapter.reader = StubReader(cover: readerCover)

            let page01 = Data([0x01, 0x02, 0x03])        // natural sort 先頭 — 落ちてはいけない
            let url = try tmpEPUBWithEntries([("page01.png", page01)])
            defer { try? FileManager.default.removeItem(at: url) }

            let data = try await CoverRefresher.extractCoverData(
                sourceURL: url, preferredName: "does-not-exist.png")
            #expect(data == readerCover)
        }
    }

    /// G48 修正ラウンド1: `BookImporter.add` の表紙生成分岐は `CoverRefresher.extractCoverData` を
    /// 通らない独自ロジック（`coverDataOverride`）。EPUB がここで表紙を作れるかをエンドツーエンドで確認する。
    @Suite("BookImporter の EPUB 表紙取り込み")
    struct BookImporterEPUBCover {
        private func makeImporter() throws -> (BookImporter, Database, URL) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bi-epub-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let db = try Database.openInMemory()
            try db.migrate()
            let fmt = try FilenameFormat(raw: "@title")
            let importer = BookImporter(database: db, bundleURL: dir, format: fmt)
            return (importer, db, dir)
        }

        @Test("表紙のある EPUB を取り込むと thumbnail.jpg が書き出される（coverFailures に落ちない）")
        func importsEPUBCover() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            let coverBytes = Data([0xFF, 0xD8, 0x02])
            EPUBAdapter.reader = StubReader(cover: coverBytes)

            let (importer, db, dir) = try makeImporter()
            let epub = dir.appendingPathComponent("sample.epub")
            try Data("zz".utf8).write(to: epub)

            let result = await importer.add(urls: [epub], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: false, userExtensions: [:])
            #expect(result.addedIDs.count == 1)
            #expect(result.coverFailures.isEmpty)
            #expect(try db.fetchAllBooks().count == 1)

            guard let id = result.addedIDs.first else {
                Issue.record("expected one added book id")
                return
            }
            let thumb = dir.appendingPathComponent("Thumbnails/\(id)/thumbnail.jpg")
            #expect(FileManager.default.fileExists(atPath: thumb.path))
            let written = try Data(contentsOf: thumb)
            #expect(written == coverBytes)
        }

        @Test("EPUB の綴じ方向が取り込み時に pageDirection へ反映される")
        func importsPageDirection() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = StubReader(cover: nil, direction: .rtl)

            let (importer, db, dir) = try makeImporter()
            let epub = dir.appendingPathComponent("sample.epub")
            try Data("zz".utf8).write(to: epub)

            let result = await importer.add(urls: [epub], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: false, userExtensions: [:])
            guard let id = result.addedIDs.first else {
                Issue.record("expected one added book id")
                return
            }
            let book = try db.fetchAllBooks().first { $0.id == id }
            #expect(book?.pageDirection == .rightToLeft)
        }

        @Test("綴じ方向が不明なら pageDirection は書かれない")
        func unknownDirectionLeavesPageDirectionNil() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = StubReader(cover: nil, direction: .unknown)

            let (importer, db, dir) = try makeImporter()
            let epub = dir.appendingPathComponent("sample.epub")
            try Data("zz".utf8).write(to: epub)

            let result = await importer.add(urls: [epub], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: false, userExtensions: [:])
            guard let id = result.addedIDs.first else {
                Issue.record("expected one added book id")
                return
            }
            let book = try db.fetchAllBooks().first { $0.id == id }
            #expect(book?.pageDirection == nil)
        }
    }

    /// G54-S4 Task 6: 「EPUB の題名を使う」設定が実際の題名の決め方を変えることを確認する。
    /// 著者の扱いは対象外（`EPUBMetadataMerge.merged` のまま・既存の作法どおり）。
    @Suite("G54-S4: EPUB の題名を使うか")
    struct BookImporterEPUBTitle {
        /// 題名・著者を差し替えられる reader。共有 `StubReader` は題名が "t" 固定のため専用に用意する。
        private struct TitleStubReader: EPUBReading {
            let title: String?
            let author: String?
            func open(url: URL) async throws -> EPUBBookInfo {
                EPUBBookInfo(title: title, author: author, language: nil, readingDirection: .unknown)
            }
            func coverImageData(url: URL, maxPixelSize: Int) async throws -> Data? { nil }
            func openImageBook(url: URL) async throws -> (any EPUBImageBookReading)? { nil }
        }

        private func makeImporter() throws -> (BookImporter, Database, URL) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bi-epub-title-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let db = try Database.openInMemory()
            try db.migrate()
            let fmt = try FilenameFormat(raw: "@title")
            let importer = BookImporter(database: db, bundleURL: dir, format: fmt)
            return (importer, db, dir)
        }

        @Test("設定 OFF なら EPUB に題名があってもファイル名から作った題名になる")
        func offUsesFilenameTitle() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = TitleStubReader(title: "EPUB Title", author: nil)

            let (importer, db, dir) = try makeImporter()
            let epub = dir.appendingPathComponent("filename-title.epub")
            try Data("zz".utf8).write(to: epub)

            let result = await importer.add(
                urls: [epub], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: false, userExtensions: [:])
            guard let id = result.addedIDs.first else {
                Issue.record("expected one added book id")
                return
            }
            let book = try db.fetchAllBooks().first { $0.id == id }
            #expect(book?.title == "filename-title")
        }

        @Test("設定 ON なら EPUB の題名になる")
        func onUsesEPUBTitle() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = TitleStubReader(title: "EPUB Title", author: nil)

            let (importer, db, dir) = try makeImporter()
            let epub = dir.appendingPathComponent("filename-title.epub")
            try Data("zz".utf8).write(to: epub)

            let result = await importer.add(
                urls: [epub], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: true, userExtensions: [:])
            guard let id = result.addedIDs.first else {
                Issue.record("expected one added book id")
                return
            }
            let book = try db.fetchAllBooks().first { $0.id == id }
            #expect(book?.title == "EPUB Title")
        }

        @Test("設定 ON でも EPUB の題名が空白だけならファイル名から作った題名に落ちる")
        func onFallsBackWhenEPUBTitleBlank() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = TitleStubReader(title: "   ", author: nil)

            let (importer, db, dir) = try makeImporter()
            let epub = dir.appendingPathComponent("filename-title.epub")
            try Data("zz".utf8).write(to: epub)

            let result = await importer.add(
                urls: [epub], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: true, userExtensions: [:])
            guard let id = result.addedIDs.first else {
                Issue.record("expected one added book id")
                return
            }
            let book = try db.fetchAllBooks().first { $0.id == id }
            #expect(book?.title == "filename-title")
        }

        @Test("著者の扱いは設定に影響されない（ON でも OFF でも既存規則どおり）")
        func authorHandlingUnaffected() async throws {
            let saved = EPUBAdapter.reader; defer { EPUBAdapter.reader = saved }
            EPUBAdapter.reader = TitleStubReader(title: "EPUB Title", author: "EPUB Author")

            let (importerOff, dbOff, dirOff) = try makeImporter()
            let epubOff = dirOff.appendingPathComponent("filename-title.epub")
            try Data("zz".utf8).write(to: epubOff)
            let resultOff = await importerOff.add(
                urls: [epubOff], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: false, userExtensions: [:])
            guard let idOff = resultOff.addedIDs.first else {
                Issue.record("expected one added book id (off)")
                return
            }
            let bookOff = try dbOff.fetchAllBooks().first { $0.id == idOff }

            let (importerOn, dbOn, dirOn) = try makeImporter()
            let epubOn = dirOn.appendingPathComponent("filename-title.epub")
            try Data("zz".utf8).write(to: epubOn)
            let resultOn = await importerOn.add(
                urls: [epubOn], autoClassifyEnabled: false, thickThreshold: 100, preferEPUBTitle: true, userExtensions: [:])
            guard let idOn = resultOn.addedIDs.first else {
                Issue.record("expected one added book id (on)")
                return
            }
            let bookOn = try dbOn.fetchAllBooks().first { $0.id == idOn }

            #expect(bookOff?.author == "EPUB Author")
            #expect(bookOn?.author == "EPUB Author")
        }
    }

    // G68: Washi 1.25.0 以降の reader は取り消された Task で失敗する。取り込みは「走り出した 1 冊は
    // 最後までやる」（G36）ので、1 冊の途中で中断が来ても表紙と EPUB のメタデータは取り切る。
    @Suite("G68: 取り込みの途中の中断で EPUB の表紙とメタデータを落とさない")
    struct ImportIgnoresCancellationMidBook {
        /// 取り消された Task では Washi の境界と同じく CancellationError を投げる。
        struct CancellationSensitiveReader: EPUBReading {
            func open(url: URL) async throws -> EPUBBookInfo {
                try Task.checkCancellation()
                return EPUBBookInfo(title: "EPUB の題", author: "著者", language: "ja", readingDirection: .rtl)
            }
            func coverImageData(url: URL, maxPixelSize: Int) async throws -> Data? {
                try Task.checkCancellation()
                return Data([1, 2, 3])
            }
            func openImageBook(url: URL) async throws -> (any EPUBImageBookReading)? { nil }
        }

        @Test("取り消された Task の中でも表紙を取り切る")
        func coverSurvivesCancellation() async {
            let url = URL(fileURLWithPath: "/tmp/g68.epub")
            let task = Task { () async -> Data? in
                withUnsafeCurrentTask { $0?.cancel() }
                return await BookImporter.epubCoverData(reader: CancellationSensitiveReader(), url: url)
            }
            #expect(await task.value == Data([1, 2, 3]))
        }

        @Test("取り消された Task の中でもメタデータを取り切る")
        func infoSurvivesCancellation() async {
            let url = URL(fileURLWithPath: "/tmp/g68.epub")
            let task = Task { () async -> EPUBBookInfo? in
                withUnsafeCurrentTask { $0?.cancel() }
                return await BookImporter.epubInfo(reader: CancellationSensitiveReader(), url: url)
            }
            #expect(await task.value?.title == "EPUB の題")
        }
    }
}
