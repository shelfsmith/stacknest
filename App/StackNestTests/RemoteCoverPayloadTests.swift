// SPDX-License-Identifier: MIT
import Testing
import AppKit
import ImageIO
import UniformTypeIdentifiers
import AppCore
@testable import StackNest

/// 試験用の小さい PDF。左下の 4 分の 1（幅 100・高さ 50）が赤、残りが緑の 200×100 の絵を 1 ページに置く。
enum SamplePDF {
    static func make(page: String = "/MediaBox[0 0 200 100]", pageCount: Int = 1) -> Data {
        let drawing = "0 1 0 rg 0 0 200 100 re f 1 0 0 rg 0 0 100 50 re f"
        var out = "%PDF-1.4\n"
        var offsets: [Int] = []
        func object(_ body: String) {
            offsets.append(out.utf8.count)
            out += "\(offsets.count) 0 obj\n\(body)\nendobj\n"
        }
        object("<</Type/Catalog/Pages 2 0 R>>")
        object(pageCount == 0 ? "<</Type/Pages/Kids[]/Count 0>>" : "<</Type/Pages/Kids[3 0 R]/Count 1>>")
        object("<</Type/Page/Parent 2 0 R \(page)/Contents 4 0 R/Resources<<>>>>")
        object("<</Length \(drawing.utf8.count)>>stream\n\(drawing)\nendstream")
        let xref = out.utf8.count
        out += "xref\n0 5\n0000000000 65535 f \n"
        out += offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        out += "trailer<</Size 5/Root 1 0 R>>\nstartxref\n\(xref)\n%%EOF"
        return Data(out.utf8)
    }

    static func locked() -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let options = [kCGPDFContextUserPassword: "u", kCGPDFContextOwnerPassword: "o"] as CFDictionary
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, options)!
        context.beginPDFPage(nil)
        context.fill(box)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}

/// 表紙に送るバイトの用意。PDF だけ 1 ページ目を画像にし、画像は元のまま。
@Suite("リモートの表紙に送るバイト")
struct RemoteCoverPayloadTests {
    private func image(_ data: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// 四隅の近く（左上・右上・左下・右下）の色。赤 R・緑 G・白 W・その他 ?。
    private func corners(_ image: CGImage) -> String {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        return [(0.1, 0.1), (0.9, 0.1), (0.1, 0.9), (0.9, 0.9)].map { x, y in
            let o = Int(y * Double(image.height)) * context.bytesPerRow + Int(x * Double(image.width)) * 4
            switch (bytes[o] > 128, bytes[o + 1] > 128, bytes[o + 2] > 128) {
            case (true, true, true): return "W"
            case (true, false, false): return "R"
            case (false, true, false): return "G"
            default: return "?"
            }
        }.joined()
    }

    /// 以前のサーバは PDF をそのまま `CoverJPEG.fromImageData` に渡していた。同じ範囲・向き・色で、粗くならないこと。
    @Test(arguments: [
        "/MediaBox[0 0 200 100]",
        "/MediaBox[0 0 200 100]/Rotate 90",
        "/MediaBox[0 0 200 100]/Rotate 180",
        "/MediaBox[0 0 200 100]/Rotate 270",
        "/MediaBox[0 0 200 100]/CropBox[50 0 200 100]",
        "/MediaBox[0 0 200 100]/CropBox[50 0 200 100]/Rotate 90",
        "/MediaBox[-50 -50 200 100]",
        "/MediaBox[-1400 -700 1600 800]",
    ])
    func firstPageMatchesWhatTheServerUsedToDraw(_ page: String) async throws {
        let pdf = SamplePDF.make(page: page)
        let sent = try await RemoteCoverPayload.bytesToSend(for: pdf)
        #expect(sent != pdf)
        let before = try image(try #require(CoverJPEG.fromImageData(pdf, maxPixelSize: 1200)))
        let after = try image(try #require(CoverJPEG.fromImageData(sent, maxPixelSize: 1200)))
        #expect(corners(after) == corners(before))
        #expect(after.width >= before.width && after.height >= before.height)
        let ratio = Double(after.width) / Double(after.height), wanted = Double(before.width) / Double(before.height)
        #expect(abs(ratio - wanted) < 0.01 * wanted)
        // サーバが縮める長辺より大きく描く（縮めた後に粗くならない）。
        let raw = try image(sent)
        #expect(max(raw.width, raw.height) == RemoteCoverPayload.longSidePixels)
    }

    /// 切り抜きは、シートが見せる `NSImage` の上の割合で送る。範囲が違うと、選んだ所とずれる。
    /// 最後の形（CropBox が MediaBox からはみ出す）は、`NSImage` がはみ出しも見せるので、それに合わせる。
    @Test("描く範囲は切り抜きのシートが見せる範囲と同じ", arguments: [
        "/MediaBox[0 0 200 100]/Rotate 90",
        "/MediaBox[0 0 200 100]/CropBox[50 0 200 100]/Rotate 90",
        "/MediaBox[0 0 200 100]/CropBox[-100 -100 400 400]",
    ])
    func drawnAreaMatchesTheCropSheet(_ page: String) async throws {
        let pdf = SamplePDF.make(page: page)
        let shown = try #require(NSImage(data: pdf)).size
        let sent = try image(try await RemoteCoverPayload.bytesToSend(for: pdf))
        #expect(abs(Double(sent.width) / Double(sent.height) - shown.width / shown.height) < 0.01)
    }

    @Test("ページの大きさが極端でも画素数は決まった範囲に収まる", arguments: [
        "/MediaBox[0 0 2000000 2000000]", "/MediaBox[0 0 0.5 0.5]", "/MediaBox[0 0 1000000 1]", "/MediaBox[0 0 1 1000000]",
        "/MediaBox[0 0 0.0000000000000000000000000000001 0.0000000000000000000000000000001]",
    ])
    func extremePagesStayBounded(_ page: String) async throws {
        let sent = try await RemoteCoverPayload.bytesToSend(for: SamplePDF.make(page: page))
        let pixels = try #require(CoverJPEG.pixelCount(of: sent))
        #expect(pixels <= RemoteCoverPayload.longSidePixels * RemoteCoverPayload.longSidePixels)
    }

    @Test("どんな辺の長さでも、画素数は上限の内か、描けない扱いになる")
    func pixelSizeIsBoundedOrRefused() {
        let sides: [CGFloat] = [0, -1, .leastNonzeroMagnitude, .leastNormalMagnitude / 100, 1e-305, 1e-200, 0.5, 200,
                                1e30, 1e300, .greatestFiniteMagnitude, .infinity, -.infinity, .nan]
        let limit = RemoteCoverPayload.longSidePixels
        for width in sides {
            for height in sides {
                guard let size = RemoteCoverPayload.pixelSize(for: CGSize(width: width, height: height)) else { continue }
                #expect((1...limit).contains(size.width) && (1...limit).contains(size.height), "\(width) x \(height)")
                // 描くときに掛ける倍率も有限。
                #expect((CGFloat(size.width) / width).isFinite && (CGFloat(size.height) / height).isFinite,
                        "\(width) x \(height)")
            }
        }
        let refused: [CGFloat] = [0, -1, .leastNonzeroMagnitude, .leastNormalMagnitude / 100, .infinity, -.infinity, .nan]
        for side in refused {
            #expect(RemoteCoverPayload.pixelSize(for: CGSize(width: side, height: 200)) == nil, "\(side)")
            #expect(RemoteCoverPayload.pixelSize(for: CGSize(width: 200, height: side)) == nil, "\(side)")
        }
        for side in refused + [1e-305] {
            #expect(RemoteCoverPayload.pixelSize(for: CGSize(width: side, height: side)) == nil, "\(side)")
        }
        #expect(RemoteCoverPayload.pixelSize(for: CGSize(width: 200, height: 100))! == (limit, limit / 2))
        #expect(RemoteCoverPayload.pixelSize(for: CGSize(width: 1e30, height: 1e30))! == (limit, limit))
    }

    /// 小さすぎる辺は、PDF を読むときに 0 になる。
    @Test("ページの辺がほとんど 0 の PDF は投げる")
    func vanishingPagesThrow() async {
        let side = "0." + String(repeating: "0", count: 200) + "1"
        await #expect(throws: RemoteCoverPayload.UndrawablePDF.self) {
            try await RemoteCoverPayload.bytesToSend(for: SamplePDF.make(page: "/MediaBox[0 0 \(side) \(side)]"))
        }
    }

    @Test("画像のファイルは元のバイトのまま", arguments: [UTType.png, .jpeg, .tiff])
    func imagesAreSentUnchanged(_ type: UTType) async throws {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        let data = out as Data
        #expect(try await RemoteCoverPayload.bytesToSend(for: data) == data)
    }

    @Test("画像でも PDF でもないバイトは変えない（断るのはサーバ）")
    func unknownBytesAreSentUnchanged() async throws {
        let data = Data("not an image".utf8)
        #expect(try await RemoteCoverPayload.bytesToSend(for: data) == data)
    }

    @Test("描けない PDF（鍵付き・0 ページ・壊れている）は投げる")
    func undrawablePDFsThrow() async {
        for (name, pdf) in [("locked", SamplePDF.locked()), ("empty", SamplePDF.make(pageCount: 0)),
                            ("broken", Data("%PDF-1.4\nbroken".utf8))] {
            await #expect(throws: RemoteCoverPayload.UndrawablePDF.self, "\(name)") {
                try await RemoteCoverPayload.bytesToSend(for: pdf)
            }
        }
    }
}
