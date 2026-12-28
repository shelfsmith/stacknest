// SPDX-License-Identifier: MIT
import Testing
import Foundation
import CoreGraphics
import ImageIO
@testable import AppCore

@Suite("CoverImageResizer")
struct CoverRefresherResizeTests {
    /// 指定サイズの単色 JPEG Data を生成する helper。
    private func makeJPEG(width: Int, height: Int) throws -> Data {
        let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = ctx.makeImage()!
        let mutable = NSMutableData()
        let dest = CGImageDestinationCreateWithData(mutable, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "test", code: 1)
        }
        return mutable as Data
    }

    private func dimensions(of data: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        return (img.width, img.height)
    }

    @Test func downsamplesLargeInput() throws {
        let big = try makeJPEG(width: 2000, height: 3000)
        let resized = try #require(CoverImageResizer.resizeJPEG(big, maxPixelSize: 1200))
        let dims = dimensions(of: resized)
        #expect(dims != nil)
        #expect(dims!.0 <= 1200 && dims!.1 <= 1200)
        #expect(max(dims!.0, dims!.1) == 1200)
    }

    @Test func keepsSmallerInputIntact() throws {
        let small = try makeJPEG(width: 800, height: 1200)
        #expect(CoverImageResizer.resizeJPEG(small, maxPixelSize: 1200) == small)
    }

    @Test func emptyInputReturnsNil() {
        #expect(CoverImageResizer.resizeJPEG(Data(), maxPixelSize: 1200) == nil)
    }

    /// 大きさは読めても、画素が 1 つも取り出せない画像。
    @Test func undecodableInputReturnsNil() throws {
        for (width, height) in [(400, 600), (2000, 3000)] {
            let jpeg = try makeJPEG(width: width, height: height)
            let scan = try #require(jpeg.range(of: Data([0xFF, 0xDA])))
            let headOnly = Data(jpeg.prefix(scan.lowerBound + 14))
            let source = try #require(CGImageSourceCreateWithData(headOnly as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            #expect(properties?[kCGImagePropertyPixelWidth] as? Int == width)
            #expect(CoverImageResizer.resizeJPEG(headOnly, maxPixelSize: 1200) == nil)
        }
    }

    /// 画素を解いて確かめるのは、受け取る表紙と同じ 1 億画素まで。
    @Test func checksPixelsOnlyUpToTheLimit() {
        #expect(CoverImageResizer.checksPixels(width: 10_000, height: 10_000))
        #expect(!CoverImageResizer.checksPixels(width: 10_001, height: 10_000))
        #expect(!CoverImageResizer.checksPixels(width: .max, height: 2))
    }

    /// とても小さい画像や JPEG でない画像も断らない。
    @Test(arguments: ["public.jpeg", "public.png", "public.heic", "public.tiff", "com.compuserve.gif"])
    func keepsTinyImagesOfAnyFormat(type: String) throws {
        let source = try #require(CGImageSourceCreateWithData(try makeJPEG(width: 5, height: 3) as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let data = NSMutableData()
        // Some machines (such as CI runners) can't write HEIC.
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return }
        #expect(CoverImageResizer.resizeJPEG(data as Data, maxPixelSize: 1200) == data as Data)
    }

    /// 終わりの欠けた画像は、描ける所までを今までどおり使う。
    @Test func keepsAPartlyReadableInput() throws {
        let partial = Data(try makeJPEG(width: 800, height: 1200).dropLast(40))
        #expect(CoverImageResizer.resizeJPEG(partial, maxPixelSize: 1200) == partial)
    }

    @Test func unreadableInputReturnsNil() async {
        let text = Data("not an image".utf8)
        #expect(CoverImageResizer.resizeJPEG(text, maxPixelSize: 1200) == nil)
        #expect(await CoverRefresher.resizeCoverDataOffMain(text, maxPixelSize: 1200) == nil)
    }
}
