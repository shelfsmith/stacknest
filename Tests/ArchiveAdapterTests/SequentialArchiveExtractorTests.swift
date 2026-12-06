// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import ArchiveAdapter

/// G18 C5: 開きっぱなし順方向リーダーの正しさ（前方 1 パス・後方はキャッシュ・既存経路と一致）。
@Suite("SequentialArchiveExtractor")
struct SequentialArchiveExtractorTests {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // ArchiveAdapterTests
            .deletingLastPathComponent()   // Tests
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(name)
    }

    private func imageNames() async throws -> [String] {
        try await LibarchiveCoverExtractor().listImageEntries(in: fixture("three_pages.zip")).names
    }

    @Test func forwardReadsReturnCorrectPngBytes() async throws {
        let names = try await imageNames()
        #expect(names == ["p1.png", "p2.png", "p10.png"])
        let ext = SequentialArchiveExtractor(url: fixture("three_pages.zip"), imageNames: Set(names))
        let pngSig = Data([0x89, 0x50, 0x4E, 0x47])
        for name in names {   // 前方順に読む（カーソルを進めるだけ）
            let data = try await ext.data(forName: name)
            #expect(data.count > 0)
            #expect(data.prefix(4) == pngSig)
        }
    }

    @Test func backwardReadHitsCacheAndStaysCorrect() async throws {
        let names = try await imageNames()
        let ext = SequentialArchiveExtractor(url: fixture("three_pages.zip"), imageNames: Set(names))
        // 末尾まで前方に進めてから、先頭へ戻る（＝通過済みはキャッシュから返る・再オープン不要）。
        let last = try await ext.data(forName: "p10.png")
        let firstAgain = try await ext.data(forName: "p1.png")
        let secondAgain = try await ext.data(forName: "p2.png")
        // 既存の stateless 経路（正解）とバイト一致することを確認する。
        let ref = LibarchiveCoverExtractor()
        let refFirst = try await ref.imageData(in: fixture("three_pages.zip"), entryName: "p1.png")
        let refSecond = try await ref.imageData(in: fixture("three_pages.zip"), entryName: "p2.png")
        let refLast = try await ref.imageData(in: fixture("three_pages.zip"), entryName: "p10.png")
        #expect(firstAgain == refFirst)
        #expect(secondAgain == refSecond)
        #expect(last == refLast)
    }

    @Test func randomAccessJumpThenNeighborsAllCorrect() async throws {
        let names = try await imageNames()
        let ext = SequentialArchiveExtractor(url: fixture("three_pages.zip"), imageNames: Set(names))
        let ref = LibarchiveCoverExtractor()
        // 途中から要求（前方ストリームで p1 も通過キャッシュされる）→ 続けて前後どちらも一致。
        for name in ["p2.png", "p1.png", "p10.png", "p2.png"] {
            let got = try await ext.data(forName: name)
            let want = try await ref.imageData(in: fixture("three_pages.zip"), entryName: name)
            #expect(got == want, "\(name) mismatch")
        }
    }

    @Test func missingEntryThrows() async throws {
        let names = try await imageNames()
        let ext = SequentialArchiveExtractor(url: fixture("three_pages.zip"), imageNames: Set(names))
        await #expect(throws: ArchiveAdapterError.self) {
            _ = try await ext.data(forName: "nonexistent.png")
        }
    }

    /// セキュリティ: 逐次読み取りの累積サイズが上限を超えたら OOM を招く前に throw する
    /// （decompression-bomb 対策）。実物の巨大アーカイブは作らず、注入した小さい上限で検証する。
    @Test func entryExceedingCapThrowsInsteadOfUnboundedGrowth() async throws {
        let names = try await imageNames()
        // p1.png は数十バイトの 1x1 PNG なので、上限 1 byte なら必ず超過する。
        let ext = SequentialArchiveExtractor(url: fixture("three_pages.zip"), imageNames: Set(names), maxEntryBytes: 1)
        await #expect(throws: ArchiveAdapterError.self) {
            _ = try await ext.data(forName: "p1.png")
        }
    }

    /// 上限を十分大きく取れば、通常サイズのページはこれまで通り抽出できる（回帰なし）。
    @Test func entryWithinCapStillExtractsNormally() async throws {
        let names = try await imageNames()
        let ext = SequentialArchiveExtractor(url: fixture("three_pages.zip"), imageNames: Set(names), maxEntryBytes: ArchiveEntrySizeLimit.maxEntryBytes)
        let data = try await ext.data(forName: "p1.png")
        #expect(data.count > 0)
    }

    /// `count` 枚の小さな PNG 風のエントリ（中身は名前）を持つ zip を作る（`/usr/bin/zip`）。名前は 001.png… の順。
    private static func makeZip(pages count: Int, in directory: URL) throws -> (url: URL, names: [String]) {
        let source = directory.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let names = (1...count).map { String(format: "%03d.png", $0) }
        for name in names { try Data("page:\(name)".utf8).write(to: source.appendingPathComponent(name)) }
        let zip = directory.appendingPathComponent("book.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = source
        process.arguments = ["-q", "-0", zip.path] + names
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return (zip, names)
    }

    private static func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seq-skip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("並びを渡すと、遠くへ飛んだとき手前のページは取り出さず、目的の近く（skipWindow 枚）だけを取り出す")
    func farJumpSkipsEarlierPages() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (zip, names) = try Self.makeZip(pages: 40, in: dir)
        let ext = SequentialArchiveExtractor(url: zip, imageNames: Set(names), pageOrder: names)
        #expect(try await ext.data(forName: "036.png") == Data("page:036.png".utf8))
        let window = SequentialArchiveExtractor.skipWindow
        #expect(await ext.extractedCountForTesting == window + 1)
        #expect(await ext.skippedCountForTesting == 35 - window)
        // 近くのページ（窓の中）は取り出し済み。
        #expect(try await ext.data(forName: "030.png") == Data("page:030.png".utf8))
        #expect(await ext.extractedCountForTesting == window + 1)
        // 読み飛ばしたページを頼むと、頭から開き直し、そこまで通過するページを全部取り出す。開き直したので、読み飛ばしの
        // 記録は消える（残りはまたカーソルより前にある）。
        #expect(try await ext.data(forName: "002.png") == Data("page:002.png".utf8))
        #expect(await ext.extractedCountForTesting == window + 3)
        #expect(await ext.skippedCountForTesting == 0)
        // 開き直した後は前へ順に読んでも開き直さない（カーソルの続きから）。
        #expect(try await ext.data(forName: "001.png") == Data("page:001.png".utf8))
        #expect(try await ext.data(forName: "003.png") == Data("page:003.png".utf8))
        #expect(try await ext.data(forName: "010.png") == Data("page:010.png".utf8))
        #expect(await ext.skippedCountForTesting == 0)
        // また遠くへ飛ぶと、手前の取り出していないページ（011〜027）だけを読み飛ばす。
        #expect(try await ext.data(forName: "040.png") == Data("page:040.png".utf8))
        #expect(await ext.skippedCountForTesting == 17)
        #expect(try await ext.data(forName: "020.png") == Data("page:020.png".utf8))
    }

    /// `count` 枚のエントリを `/usr/bin/tar`（bsdtar）で `arguments` の形式の書庫にする（中身は名前）。
    private static func makeWithTar(pages count: Int, in directory: URL, fileName: String,
                                    arguments: [String]) throws -> (url: URL, names: [String]) {
        let source = directory.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let names = (1...count).map { String(format: "%03d.png", $0) }
        for name in names { try Data("page:\(name)".utf8).write(to: source.appendingPathComponent(name)) }
        let out = directory.appendingPathComponent(fileName)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.currentDirectoryURL = source
        process.arguments = arguments + [out.path] + names
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return (out, names)
    }

    @Test("読み飛ばしが位置を移すだけで済む形式（圧縮していない tar）でも読み飛ばす")
    func plainTarSkipsFarPages() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (tar, names) = try Self.makeWithTar(pages: 30, in: dir, fileName: "book.cbt", arguments: ["-cf"])
        let ext = SequentialArchiveExtractor(url: tar, imageNames: Set(names), pageOrder: names)
        #expect(try await ext.data(forName: "030.png") == Data("page:030.png".utf8))
        #expect(await ext.skippedCountForTesting == 29 - SequentialArchiveExtractor.skipWindow)
        #expect(try await ext.data(forName: "001.png") == Data("page:001.png".utf8))
    }

    @Test(
        "読み飛ばしにも伸長が要る形式（gzip の tar・7z）では読み飛ばさず、これまでどおり通過したページを全部取り出す",
        arguments: [("book.tgz", ["-czf"]), ("book.cb7", ["--format", "7zip", "-cf"])] as [(String, [String])])
    func compressedStreamsDoNotSkip(fileName: String, arguments: [String]) async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, names) = try Self.makeWithTar(pages: 30, in: dir, fileName: fileName, arguments: arguments)
        let ext = SequentialArchiveExtractor(url: url, imageNames: Set(names), allowsCompressedTar: true, pageOrder: names)
        #expect(try await ext.data(forName: "030.png") == Data("page:030.png".utf8))
        #expect(await ext.skippedCountForTesting == 0)
        #expect(await ext.extractedCountForTesting == 30)
    }

    @Test("読み飛ばしたページを頼んだときの読み直しでも、壊れていない限りページを返す（頭から開き直して読む）")
    func skippedPageReadAfterFarJump() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (zip, names) = try Self.makeZip(pages: 30, in: dir)
        let ext = SequentialArchiveExtractor(url: zip, imageNames: Set(names), pageOrder: names)
        #expect(try await ext.data(forName: "030.png") == Data("page:030.png".utf8))
        // 読み飛ばしたページの後の、無い名前（差し替え後に消えたページなど）は、読み直しても無ければ noImageEntry。
        await #expect(throws: ArchiveAdapterError.self) { try await ext.data(forName: "missing.png") }
        #expect(try await ext.data(forName: "005.png") == Data("page:005.png".utf8))
    }

    @Test("並びを渡さなければ、これまでどおり通過したページを全部取り出す")
    func withoutPageOrderEverythingPassedIsExtracted() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (zip, names) = try Self.makeZip(pages: 20, in: dir)
        let ext = SequentialArchiveExtractor(url: zip, imageNames: Set(names))
        #expect(try await ext.data(forName: "018.png") == Data("page:018.png".utf8))
        #expect(await ext.extractedCountForTesting == 18)
        #expect(await ext.skippedCountForTesting == 0)
    }

    @Test("前から順に読むときは何も読み飛ばさない(窓の中を進むだけ)")
    func sequentialReadingSkipsNothing() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (zip, names) = try Self.makeZip(pages: 30, in: dir)
        let ext = SequentialArchiveExtractor(url: zip, imageNames: Set(names), pageOrder: names)
        for name in names { #expect(try await ext.data(forName: name) == Data("page:\(name)".utf8)) }
        #expect(await ext.skippedCountForTesting == 0)
        #expect(await ext.extractedCountForTesting == 30)
    }

    /// 無圧縮の zip（`/usr/bin/zip -0`）を作り、`corrupt` のエントリの中身の 1 バイトを書き換える（CRC が合わなくなる）。
    private static func makeZipWithBadEntry(pages count: Int, corrupt: Int, in directory: URL) throws -> (url: URL, names: [String]) {
        try makeZipWithBadEntries(pages: count, corrupt: [corrupt], in: directory)
    }

    private static func makeZipWithBadEntries(pages count: Int, corrupt: Set<Int>, in directory: URL) throws -> (url: URL, names: [String]) {
        let source = directory.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let names = (1...count).map { String(format: "%03d.png", $0) }
        for name in names { try Data(String(repeating: "page:\(name);", count: 20).utf8).write(to: source.appendingPathComponent(name)) }
        let zip = directory.appendingPathComponent("book.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = source
        process.arguments = ["-q", "-0", zip.path] + names
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        // ローカルヘッダを先頭から辿り、corrupt 番目（1 始まり）のエントリの中身の真ん中を書き換える。
        var bytes = [UInt8](try Data(contentsOf: zip))
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        var offset = 0
        for index in 1...count {
            try #require(u32(offset) == 0x0403_4B50)
            let size = u32(offset + 18), nameLength = u16(offset + 26), extraLength = u16(offset + 28)
            let dataStart = offset + 30 + nameLength + extraLength
            if corrupt.contains(index) { bytes[dataStart + size / 2] ^= 0xFF }
            offset = dataStart + size
        }
        try Data(bytes).write(to: zip)
        return (zip, names)
    }

    @Test("途中のエントリの中身が壊れていても、それより後のページは読める（壊れたページだけが失敗する）")
    func laterPagesSurviveABadEntry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seq-bad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (zip, names) = try Self.makeZipWithBadEntry(pages: 6, corrupt: 3, in: dir)
        let ext = SequentialArchiveExtractor(url: zip, imageNames: Set(names))
        let page5 = try await ext.data(forName: "005.png")
        #expect(page5 == Data(String(repeating: "page:005.png;", count: 20).utf8))
        #expect(try await ext.data(forName: "001.png") == Data(String(repeating: "page:001.png;", count: 20).utf8))
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "003.png") }
        #expect(try await ext.data(forName: "006.png") == Data(String(repeating: "page:006.png;", count: 20).utf8))
    }

    private static func page(_ name: String) -> Data { Data(String(repeating: "page:\(name);", count: 20).utf8) }

    @Test("壊れたエントリはその場で読み飛ばして先へ進み（開き直さない）、壊れたページを頼み直すと、残りを取り出さずに頭から開き直す")
    func badEntriesAreSkippedInPlaceAndRetriedFromTheStart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seq-bad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (zip, names) = try Self.makeZipWithBadEntries(pages: 10, corrupt: [3, 5], in: dir)
        let ext = SequentialArchiveExtractor(url: zip, imageNames: Set(names))
        #expect(try await ext.data(forName: "007.png") == Self.page("007.png"))
        #expect(await ext.resetCountForTesting == 0, "CRC の不一致はハンドルを壊さないので、開き直さない")
        #expect(await ext.extractedCountForTesting == 5)
        // 壊れたページ: 1 回目は頭から読み直して（カーソルの先にあるので）失敗、そこで止まり残りは取り出さない。
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "003.png") }
        #expect(await ext.resetCountForTesting == 1)
        #expect(await ext.extractedCountForTesting == 5)
        // もう一度頼んでも、開き直しは 1 回だけ（同じ失敗を 2 度は繰り返さない）。
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "003.png") }
        #expect(await ext.resetCountForTesting == 2)
        // 後のページは読める。
        #expect(try await ext.data(forName: "010.png") == Self.page("010.png"))
        #expect(try await ext.data(forName: "004.png") == Self.page("004.png"))
    }

    // MARK: - 読み飛ばし（並びを渡したとき）と壊れたエントリの両方がかかわるとき

    /// 両方をまたぐ試験の 1 エントリの上限（下の大きいページだけがこれを超える）。
    private static let smallEntryCap = 2048

    /// `count` 枚の書庫を作り、`bad` 番目（1 始まり）のページの中身を読めなくする。zip は中身の 1 バイトを書き換えて CRC を
    /// 合わなくする（壊れたエントリ）。tar 系（`kind` が tar・tgz・7z）は壊さない: 中身に CRC が無いので、そのページだけ
    /// `smallEntryCap` より大きくする（1 エントリの上限超え。中身を読めないエントリとして扱われる）。tar 系で試しているのは
    /// 「上限を超えるエントリ」で、中身の壊れたエントリではない。中身はどれも `page(_:)`（大きいページを除く）。
    private static func makeBookWithUnreadablePage(_ kind: String, pages count: Int, bad: Int,
                                            in directory: URL) throws -> (url: URL, names: [String]) {
        if kind == "zip" { return try makeZipWithBadEntries(pages: count, corrupt: [bad], in: directory) }
        let (fileName, arguments): (String, [String]) = switch kind {
        case "tar": ("book.cbt", ["-cf"])
        case "tgz": ("book.tgz", ["-czf"])
        default: ("book.cb7", ["--format", "7zip", "-cf"])
        }
        let source = directory.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let names = (1...count).map { String(format: "%03d.png", $0) }
        for (offset, name) in names.enumerated() {
            let data = offset + 1 == bad ? Data(repeating: 0x78, count: smallEntryCap * 4) : page(name)
            try data.write(to: source.appendingPathComponent(name))
        }
        let out = directory.appendingPathComponent(fileName)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.currentDirectoryURL = source
        process.arguments = arguments + [out.path] + names
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return (out, names)
    }

    private static func extractor(_ book: (url: URL, names: [String])) -> SequentialArchiveExtractor {
        SequentialArchiveExtractor(url: book.url, imageNames: Set(book.names), maxEntryBytes: smallEntryCap,
                                   allowsCompressedTar: true, pageOrder: book.names)
    }

    @Test("読み飛ばす範囲に読めないエントリ（zip は壊れた中身・tar は上限を超える大きさ）があっても、遠くのページは読める（読めないエントリは読まずに通り過ぎる）",
          arguments: ["zip", "tar"])
    func farPageReadsPastCorruptEntryInSkippedRange(kind: String) async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeBookWithUnreadablePage(kind, pages: 20, bad: 5, in: dir))
        #expect(try await ext.data(forName: "018.png") == Self.page("018.png"))
        // 001〜009 は読み飛ばした（壊れた 005 も含む。中身を読まないので、壊れているとはまだ分からない）。
        #expect(await ext.skippedCountForTesting == 17 - SequentialArchiveExtractor.skipWindow)
        #expect(await ext.extractedCountForTesting == SequentialArchiveExtractor.skipWindow + 1)
        #expect(await ext.resetCountForTesting == 0)
    }

    @Test("読み飛ばした読めないページを頼むと、開き直しは 1 回だけでそのページだけが失敗し、後のページは開き直さずに読める",
          arguments: ["zip", "tar"])
    func skippedCorruptPageFailsAloneWhenRequested(kind: String) async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeBookWithUnreadablePage(kind, pages: 20, bad: 5, in: dir))
        #expect(try await ext.data(forName: "018.png") == Self.page("018.png"))
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "005.png") }
        #expect(await ext.resetCountForTesting == 1, "読み飛ばしたページのための開き直しの後に、同じページのためにもう一度開き直さない")
        // 001〜004 は開き直しの道で取り出した。読み飛ばしの記録は開き直しで消えている。
        #expect(await ext.extractedCountForTesting == SequentialArchiveExtractor.skipWindow + 1 + 4)
        #expect(await ext.skippedCountForTesting == 0)
        #expect(try await ext.data(forName: "006.png") == Self.page("006.png"))
        #expect(try await ext.data(forName: "001.png") == Self.page("001.png"))
        #expect(await ext.resetCountForTesting == 1)
    }

    @Test("開き直しの上限（ARCHIVE_FATAL）を使い切った後でも、壊れていない読み飛ばしたページは別の要求で読める")
    func skippedPagesStayReadableAfterRetryLimit() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeZipWithBadEntries(pages: 30, corrupt: [], in: dir))   // 中身は壊さない
        let fatal = Set(["002.png", "003.png", "004.png", "005.png"])
        #expect(fatal.count == SequentialArchiveExtractor.maxBadEntryReopens)
        await ext.setFatalEntriesForTesting(fatal)
        // 遠くへ飛ぶ: 001〜021 を読み飛ばす（FATAL のエントリも中身を読まないので、何も起きない）。
        #expect(try await ext.data(forName: "030.png") == Self.page("030.png"))
        #expect(await ext.resetCountForTesting == 0)
        // 読み飛ばしたページを頼む: 読み飛ばしのための開き直し 1 回 ＋ FATAL による開き直しを上限の 4 回まで使い切って読める。
        // 読み飛ばしのための開き直しは上限に数えない。
        #expect(try await ext.data(forName: "009.png") == Self.page("009.png"))
        #expect(await ext.resetCountForTesting == 1 + SequentialArchiveExtractor.maxBadEntryReopens)
        // FATAL のページそのものは、それだけが失敗する。
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "003.png") }
        #expect(await ext.resetCountForTesting == 2 + SequentialArchiveExtractor.maxBadEntryReopens)
        // 別の要求でまた読み飛ばす（010〜012）。
        #expect(try await ext.data(forName: "021.png") == Self.page("021.png"))
        #expect(await ext.skippedCountForTesting > 0)
        // 上限を使い切った後でも、読み飛ばしたページは読める。FATAL のエントリは記録から読み飛ばすので、開き直しは 1 回だけ。
        #expect(try await ext.data(forName: "011.png") == Self.page("011.png"))
        #expect(await ext.resetCountForTesting == 3 + SequentialArchiveExtractor.maxBadEntryReopens)
    }

    @Test("読み飛ばした壊れたページを 3 回続けて頼んでも、開き直しは頼むごとに 1 回だけ")
    func noReopenLoopOnRepeatedCorruptRequest() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeBookWithUnreadablePage("zip", pages: 20, bad: 5, in: dir))
        #expect(try await ext.data(forName: "018.png") == Self.page("018.png"))
        for attempt in 1...3 {
            await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "005.png") }
            #expect(await ext.resetCountForTesting == attempt)
        }
        #expect(try await ext.data(forName: "019.png") == Self.page("019.png"))
    }

    @Test("読み飛ばしにも伸長が要る形式（gzip の tar・7z）では、1 エントリの上限を超えるエントリがあっても読み飛ばさずに取り出す",
          arguments: ["tgz", "7z"])
    func compressedStreamsReadPastAnOversizedEntryWithoutSkipping(kind: String) async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeBookWithUnreadablePage(kind, pages: 20, bad: 5, in: dir))
        #expect(try await ext.data(forName: "018.png") == Self.page("018.png"))
        #expect(await ext.skippedCountForTesting == 0)
        #expect(await ext.extractedCountForTesting == 17, "005 だけを除いて、通過したページを全部取り出す")
        #expect(await ext.resetCountForTesting == 0, "上限を超えるエントリはその場で通り過ぎる")
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "005.png") }
        #expect(await ext.resetCountForTesting == 1)
        #expect(try await ext.data(forName: "006.png") == Self.page("006.png"))
    }

    @Test("一度読めなかったページも、後で読めたら読めないエントリの記録から外れ、読み飛ばしの記録はカーソルと食い違わない")
    func readablePageLeavesTheUnreadableRecord() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeZipWithBadEntries(pages: 20, corrupt: [], in: dir))
        // 015（018 の近く）の読み取りが一時的に失敗する（ネットワーク上の書庫など）。
        await ext.setFatalEntriesForTesting(["015.png"])
        #expect(try await ext.data(forName: "018.png") == Self.page("018.png"))
        #expect(await ext.unreadableCountForTesting == 1)
        #expect(await ext.skippedCountForTesting == 17 - SequentialArchiveExtractor.skipWindow)
        // 失敗が収まってから頼むと読め、記録から外れる。頭から開き直したので、読み飛ばしの記録はこの読みで読み飛ばした分だけ。
        await ext.setFatalEntriesForTesting([])
        #expect(try await ext.data(forName: "015.png") == Self.page("015.png"))
        #expect(await ext.unreadableCountForTesting == 0)
        #expect(await ext.skippedCountForTesting == 14 - SequentialArchiveExtractor.skipWindow)
        #expect(try await ext.data(forName: "003.png") == Self.page("003.png"))
        #expect(await ext.skippedCountForTesting == 0)
    }

    @Test("ARCHIVE_FATAL が上限を超えると、その要求は失敗するが、次の要求でページを読める（頭から開き直した要求は 4 回まで越える）")
    func skippedPageReadableOnNextRequestAfterCapExceeded() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeZipWithBadEntries(pages: 30, corrupt: [], in: dir))
        let fatal = Set((2...6).map { String(format: "%03d.png", $0) })
        #expect(fatal.count == SequentialArchiveExtractor.maxBadEntryReopens + 1)
        await ext.setFatalEntriesForTesting(fatal)
        #expect(try await ext.data(forName: "030.png") == Self.page("030.png"))
        // 読み飛ばしたページの要求: 読み飛ばしのための開き直し 1 回 ＋ FATAL による開き直し 4 回の後、5 つ目の FATAL で失敗。
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "009.png") }
        #expect(await ext.resetCountForTesting == 1 + SequentialArchiveExtractor.maxBadEntryReopens)
        #expect(await ext.unreadableCountForTesting == fatal.count)
        // 次の要求: FATAL のエントリは記録から読み飛ばすので、開き直さずに読める。
        #expect(try await ext.data(forName: "009.png") == Self.page("009.png"))
        #expect(await ext.resetCountForTesting == 1 + SequentialArchiveExtractor.maxBadEntryReopens)
    }

    @Test("前へ読む要求は FATAL のエントリを 5 つまで越える（上限の 4 回 ＋ 再試行）。6 つ目で失敗し、次の要求で読める",
          arguments: [5, 6])
    func forwardRequestSurvivesFiveFatalEntries(fatalCount: Int) async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeZipWithBadEntries(pages: 12, corrupt: [], in: dir))
        await ext.setFatalEntriesForTesting(Set((2..<(2 + fatalCount)).map { String(format: "%03d.png", $0) }))
        if fatalCount <= SequentialArchiveExtractor.maxBadEntryReopens + 1 {
            #expect(try await ext.data(forName: "010.png") == Self.page("010.png"))
        } else {
            await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "010.png") }
            #expect(try await ext.data(forName: "010.png") == Self.page("010.png"))
        }
        // どちらも開き直しは上限の 4 回 ＋ 再試行の 1 回。
        #expect(await ext.resetCountForTesting == SequentialArchiveExtractor.maxBadEntryReopens + 1)
        #expect(await ext.unreadableCountForTesting == fatalCount)
    }

    @Test("まだ見ていない読めないエントリの後ろにある、読み飛ばした読めるページは、開き直し 1 回で読める", arguments: ["zip", "tar"])
    func skippedGoodPageBehindUnseenCorruptEntry(kind: String) async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = Self.extractor(try Self.makeBookWithUnreadablePage(kind, pages: 20, bad: 5, in: dir))
        #expect(try await ext.data(forName: "018.png") == Self.page("018.png"))
        #expect(await ext.unreadableCountForTesting == 0, "読み飛ばしたので、005 が壊れているとはまだ分からない")
        #expect(try await ext.data(forName: "007.png") == Self.page("007.png"))
        #expect(await ext.resetCountForTesting == 1)
        #expect(await ext.unreadableCountForTesting == 1, "005 は通るときに読まれて記録される")
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "005.png") }
    }

    @Test("読めないと分かっているページは、遠くへ飛ぶときに通っても読み飛ばしの記録に入れない（頼み直しで手前を全部取り出さない）")
    func knownUnreadablePageIsNotRecordedAsSkipped() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 015 の中身の CRC が合わない（skipWindow より後ろのページ）。
        let ext = Self.extractor(try Self.makeZipWithBadEntries(pages: 30, corrupt: [15], in: dir))
        // 015 を読む: 失敗し、読めないエントリとして記録される（手前の 001〜006 は読み飛ばし、007〜014 を取り出す）。
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "015.png") }
        #expect(await ext.unreadableCountForTesting == 1)
        // 001 へ飛ぶ（読み飛ばしたページなので頭から開き直して 001 だけ取り出す）。
        #expect(try await ext.data(forName: "001.png") == Self.page("001.png"))
        // 015 より遠くへ飛ぶ: カーソルは 001 の後から進み、015 を通る。
        #expect(try await ext.data(forName: "030.png") == Self.page("030.png"))
        let extractedBefore = await ext.extractedCountForTesting
        // 015 を頼み直す: 読み飛ばしたページとしてではなく、読めなかったページとして頭から読み直す（手前は同じ決まりで
        // 読み飛ばし、取り出していない 002〜006 を取り出さない）。
        await #expect(throws: ArchiveAdapterError.self) { _ = try await ext.data(forName: "015.png") }
        #expect(await ext.extractedCountForTesting == extractedBefore, "015 の手前のページを全部取り出さない")
    }
}
