// SPDX-License-Identifier: MIT
import Testing
import AppKit
import ImageIO
import UniformTypeIdentifiers
import AppCore
import RemoteClient
@testable import StackNest

/// 表紙にするファイルの選択とドロップ。PDF は 1 ページ目を画像に直してから切り抜きのシートに渡す。
@MainActor
@Suite("表紙にするファイルの選択")
struct CoverFileSelectionTests {
    @Test("PDF と画像を選べる")
    func pdfFilesCanBeChosen() {
        #expect(DetailPaneView.coverFileTypes.contains(.pdf))
        #expect(DetailPaneView.coverFileTypes.contains(.image))
    }

    @Test("PDF は JPEG になり、送る前の用意をもう一度通しても変わらない")
    func aPDFBecomesAnImage() async throws {
        let draft = try await DetailPaneView.externalCoverDraft(from: SamplePDF.make())
        #expect(!draft.data.starts(with: Data("%PDF-".utf8)))
        let source = try #require(CGImageSourceCreateWithData(draft.data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        #expect(CGImageSourceCreateImageAtIndex(source, 0, nil) != nil)
        #expect(draft.image.size.width == draft.image.size.height * 2)
        #expect(try await RemoteCoverPayload.bytesToSend(for: draft.data) == draft.data)
    }

    @Test("画像のバイトは変えない")
    func anImageIsUnchanged() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(try await DetailPaneView.externalCoverDraft(from: png).data == png)
    }

    @Test("描けない PDF は投げる")
    func anUndrawablePDFThrows() async {
        await #expect(throws: RemoteCoverPayload.UndrawablePDF.self) {
            _ = try await DetailPaneView.externalCoverDraft(from: Data("%PDF-1.4\nbroken".utf8))
        }
    }

    @Test("画像でも PDF でもないファイルは、描けない PDF とは別の失敗にする（画面は黙る）")
    func otherFilesAreNotReportedAsPDFs() async {
        await #expect(throws: DetailPaneView.NotAnImage.self) {
            _ = try await DetailPaneView.externalCoverDraft(from: Data("not an image".utf8))
        }
    }

    @Test("使えない PDF の文は、リモートの窓では一覧の上の帯に出る")
    func theRemoteWindowShowsTheReason() throws {
        let state = RemoteLibraryState(
            client: RemoteLibraryClient(baseURL: try #require(URL(string: "http://127.0.0.1:1/")), deviceToken: "device"),
            serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)", libraryName: "G86", locked: false,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: .temporary())
        state.presentDetailPaneError(.unusableCoverPDF)
        #expect(state.errorText == "この PDF は表紙に使えません")
    }
}
