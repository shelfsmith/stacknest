// SPDX-License-Identifier: MIT
import AppCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// リモートの書庫の表紙に送るバイトを用意する。サーバは画像だけを受け取り、PDF は断るので、
/// PDF のときだけ 1 ページ目を画像に描く。画像はそのまま送る。
enum RemoteCoverPayload {
    /// 描けない PDF（鍵付き・0 ページ・壊れている）。
    struct UndrawablePDF: Error {}

    /// 描く画像の長辺。サーバが表紙に縮める大きさの 2 倍にして、縮めた後に粗くならないようにする。
    /// 元のページの大きさによらず一定なので、画素数もここで決まる。
    static let longSidePixels = 2_400

    /// 送るバイトを返す。描く処理は呼び出し側の actor の外で行う。
    static func bytesToSend(for data: Data) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            guard isPDF(data) else { return data }
            guard let image = firstPageImage(of: data) else { throw UndrawablePDF() }
            return image
        }.value
    }

    private static func isPDF(_ data: Data) -> Bool {
        if data.starts(with: Data("%PDF-".utf8)) { return true }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return false }
        return type as String == UTType.pdf.identifier
    }

    /// `page` の大きさのページを描く画素数。長辺は `longSidePixels`、短辺は 1 以上。
    /// 辺が 0 以下・有限でない・倍率が有限にならないほど小さいときは nil（描けない）。
    static func pixelSize(for page: CGSize) -> (width: Int, height: Int)? {
        guard page.width.isFinite, page.height.isFinite, page.width > 0, page.height > 0 else { return nil }
        let scale = CGFloat(longSidePixels) / max(page.width, page.height)
        guard scale.isFinite else { return nil }
        let width = max(1, Int((page.width * scale).rounded()))
        let height = max(1, Int((page.height * scale).rounded()))
        // A side drawn as one pixel is scaled more than the page as a whole.
        guard (CGFloat(width) / page.width).isFinite, (CGFloat(height) / page.height).isFinite else { return nil }
        return (width, height)
    }

    /// 1 ページ目を白地の JPEG に描く。範囲（CropBox）と向きは、切り抜きのシートが見せる `NSImage` と同じ。
    /// 切り抜きは割合で送るので、範囲が違うとずれる。
    private static func firstPageImage(of data: Data) -> Data? {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider), document.isUnlocked,
              let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        let sideways = page.rotationAngle % 180 != 0
        let shown = sideways ? CGSize(width: box.height, height: box.width) : box.size
        guard let (width, height) = pixelSize(for: shown),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        // `getDrawingTransform` は拡大しないので、拡大は先に掛け、変換には元の大きさを渡す。
        context.scaleBy(x: CGFloat(width) / shown.width, y: CGFloat(height) / shown.height)
        context.concatenate(page.getDrawingTransform(
            .cropBox, rect: CGRect(origin: .zero, size: shown), rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { return nil }
        return CoverJPEG.whiteBacked(image, maxPixelSize: longSidePixels)
    }
}
