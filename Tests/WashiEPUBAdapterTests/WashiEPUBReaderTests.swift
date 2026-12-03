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

    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("washi-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
