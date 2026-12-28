// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// B19 (Phase 2.5h): cover の JPEG Data を `maxPixelSize` で resize したものに変換する純粋関数。
/// `maxPixelSize` 以下の入力はそのまま返す (品質維持)。空・大きさを測れない・画素を取り出せないデータは nil。
/// 途中で切れていても、描ける所があれば使う。
public enum CoverImageResizer {
    /// 画素を解いて確かめる大きさか。とても大きい画像は、確かめのためだけに解かない。
    static func checksPixels(width: Int, height: Int) -> Bool {
        CoverJPEG.pixelCount(width: width, height: height).map { $0 <= 100_000_000 } ?? false
    }

    public static func resizeJPEG(_ data: Data, maxPixelSize: Int) -> Data? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        // 既存 size 計測
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, opts as CFDictionary) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil  // 画像として読めない
        }
        // The size comes from the header; without pixels the cover would be blank.
        // JPEG can be checked at 1/8 size, which is several times faster. Other formats reject valid images that way.
        var checkOpts = opts
        if CGImageSourceGetType(source) as String? == UTType.jpeg.identifier {
            checkOpts[kCGImageSourceSubsampleFactor] = 8
        }
        if checksPixels(width: w, height: h),
           CGImageSourceCreateImageAtIndex(source, 0, checkOpts as CFDictionary)?.dataProvider?.data == nil {
            return nil
        }
        if max(w, h) <= maxPixelSize {
            return data
        }
        // resize 書き出し
        let writeOpts: [CFString: Any] = [
            kCGImageDestinationImageMaxPixelSize: maxPixelSize,
            kCGImageDestinationLossyCompressionQuality: 0.85
        ]
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImageFromSource(dest, source, 0, writeOpts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return mutable as Data
    }
}
