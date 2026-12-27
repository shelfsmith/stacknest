// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// B19 (Phase 2.5h): cover の JPEG Data を `maxPixelSize` で resize したものに変換する純粋関数。
/// `maxPixelSize` 以下の入力はそのまま返す (品質維持)。空・大きさを測れない・書き出せないデータは nil。
/// 上限以下のものは大きさを測るだけで、全体のデコードはしない。
public enum CoverImageResizer {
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
