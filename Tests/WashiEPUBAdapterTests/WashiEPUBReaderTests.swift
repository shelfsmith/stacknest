// SPDX-License-Identifier: MIT
import Foundation
import Testing
import EPUBAdapter
import EPUBAdapterTestSupport
@testable import WashiEPUBAdapter

@Suite("Washi 実装")
struct WashiEPUBReaderTests {
    @Test("契約テストを通る")
    func contract() async throws {
        try await EPUBReadingContract.run(WashiEPUBReader())
    }

    @Test("綴じ方向は rawValue で写す")
    func direction() {
        #expect(WashiEPUBReader.direction(rawValue: "rtl") == .rtl)
        #expect(WashiEPUBReader.direction(rawValue: "LTR") == .ltr)
        #expect(WashiEPUBReader.direction(rawValue: "default") == .unknown)
    }

    // G68: Washi 1.25.0 から、取り消された Task では読み取りが CancellationError を投げる。
    // 取り消しを「画像本でない」「表紙なし」「開けない」に化けさせると、負のキャッシュや
    // 表紙の記録に誤った結果が残るので、境界でそのまま投げ直す。

    @Test("取り消された openImageBook は nil ではなく CancellationError を投げる")
    func openImageBookRethrowsCancellation() async throws {
        let url = try MinimalEPUB.makeImageBook(in: tmpDir(), pages: 3, direction: "rtl")
        let task = Task { () async throws -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WashiEPUBReader().openImageBook(url: url) != nil
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("取り消された coverImageData は nil ではなく CancellationError を投げる")
    func coverImageDataRethrowsCancellation() async throws {
        let url = try MinimalEPUB.make(in: tmpDir(), title: "表紙の本", author: nil, withCover: true)
        let task = Task { () async throws -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WashiEPUBReader().coverImageData(url: url, maxPixelSize: 1200) != nil
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("取り消された open は cannotOpen ではなく CancellationError を投げる")
    func openRethrowsCancellation() async throws {
        let url = try MinimalEPUB.make(in: tmpDir(), title: "開く本", author: nil, withCover: false)
        let task = Task { () async throws -> String? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WashiEPUBReader().open(url: url).title
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    // G71（G68 (1)）: 上の 3 件は入口の Task.checkCancellation() で止まり、Washi の inflate の中の
    // 取り消しの確かめ（ZipArchive.inflate の出力窓ごとの Task.isCancelled）を通らない。
    // 取り消さずに開いた画像本から、取り消し済みの Task で圧縮（deflate）された画像を読むと、
    // imageData(at:) → resource(at:) → ZipArchive.data(forEntry:) → inflate の道に他の確かめは無いので、
    // inflate の中の確かめで必ず止まる（時間に頼らない）。素材の画像が無圧縮（stored）だと
    // inflate を通らずにデータが返り、この試験は落ちる。
    @Test("取り消された Task で画像本の画像を読むと、Washi の inflate の中で CancellationError を投げる")
    func imageDataThrowsCancellationInsideInflate() async throws {
        let url = try MinimalEPUB.makeImageBook(in: tmpDir(), pages: 3, direction: "rtl")
        let book = try #require(try await WashiEPUBReader().openImageBook(url: url))
        let task = Task { () async throws -> Data in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await book.imageData(at: 0)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("washi-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
