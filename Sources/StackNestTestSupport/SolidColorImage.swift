// SPDX-License-Identifier: MIT

import AppKit
import CoreGraphics

/// 一色で塗りつぶした `width` x `height` 画素の画像を作る（試験の素材用）。
///
/// sRGB・8 bit・premultipliedLast のビットマップの `CGContext` に塗り、できた `CGImage` を
/// `NSImage(cgImage:size:)` で包む。AppKit の描画の文脈（`NSImage` にフォーカスを当てて描く方法）は
/// 使わないので、並行に走る試験どうしが描画の文脈を取り合わない（spec G71 §4.3）。
/// 色の期待値は、呼び出し側が描いた画像の画素を読んで取る（色空間の変換で値が動くため）。
public func solidColorImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) -> NSImage {
    precondition(width > 0 && height > 0, "solidColorImage: size must be positive")
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
              data: nil,
              width: width,
              height: height,
              bitsPerComponent: 8,
              bytesPerRow: 0,
              space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        fatalError("solidColorImage: failed to create CGContext")
    }
    let components: [CGFloat] = [CGFloat(red) / 255, CGFloat(green) / 255, CGFloat(blue) / 255, 1]
    guard let color = CGColor(colorSpace: space, components: components) else {
        fatalError("solidColorImage: failed to create CGColor")
    }
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else {
        fatalError("solidColorImage: failed to make CGImage")
    }
    return NSImage(cgImage: image, size: NSSize(width: width, height: height))
}
