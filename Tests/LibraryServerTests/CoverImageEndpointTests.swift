// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppKit
import ImageIO
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
import LibraryStore
import StackNestTestSupport
@testable import LibraryServer

/// G4b: サーバ `PUT /libraries/:lib/books/:id/cover-image`。
/// 画像バイトを thumbnail.jpg として保存し、coverImageName="@external" ＋任意 crop を設定する。
@Suite("PUT cover-image endpoint")
struct CoverImageEndpointTests {

    private func makeApp(_ lib: ServedLibrary, editToken: String? = "W") -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: editToken),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
    }

    /// 32x32 の赤 JPEG を生成する。
    private func redJPEG() -> Data {
        let img = solidColorImage(width: 32, height: 32, red: 255, green: 0, blue: 0)
        let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
        return rep.representation(using: .jpeg, properties: [:])!
    }

    /// クエリ値を安全に percent-encode（JSON をそのまま query に載せるため）。
    private func encodeQuery(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }

    /// RW で赤 JPEG を PUT → 200・coverImageName=="@external"・thumbnail 生成・GET cover 200・crop 反映。
    @Test func putCoverImageStoresExternalCover() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImg1", bookCount: 1)
        defer { fixture.cleanup() }
        let bookID = 1
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        let thumb = lib.bundleURL
            .appendingPathComponent("Thumbnails/\(bookID)")
            .appendingPathComponent("thumbnail.jpg")
        #expect(!FileManager.default.fileExists(atPath: thumb.path))
        let cropJSON = BookRow.encodeCoverCropRect(CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover-image?crop=\(encodeQuery(cropJSON))",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "image/jpeg"],
                body: .init(bytes: Array(redJPEG()))
            ) { resp in
                #expect(resp.status == .ok)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let dto = try decoder.decode(BookDetailDTO.self, from: Data(buffer: resp.body))
                #expect(dto.coverImageName == "@external")
            }
            // GET cover は 200 で差し替え済み画像を返す。
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover",
                method: .get, headers: [.authorization: "Bearer R"]
            ) { resp in
                #expect(resp.status == .ok)
                #expect(Data(buffer: resp.body).count > 0)
            }
        }
        // ディスクに thumbnail.jpg が生成されている。
        #expect(FileManager.default.fileExists(atPath: thumb.path))
        // crop も DB に反映されている。
        #expect(try fixture.db.fetchBook(id: bookID)?.coverCropRect != nil)
        // coverImageName が @external として永続化されている。
        #expect(try fixture.db.fetchBook(id: bookID)?.coverImageName == "@external")
    }

    /// R（読取）トークンでは 403。
    @Test func putCoverImageRequiresWrite() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImg2", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/cover-image",
                method: .put,
                headers: [.authorization: "Bearer R", .contentType: "image/jpeg"],
                body: .init(bytes: Array(redJPEG()))
            ) { resp in
                #expect(resp.status == .forbidden)
            }
        }
    }

    /// 空ボディは 400。
    @Test func putCoverImageNonImageIsBadRequest() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImgNI", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/cover-image",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "image/jpeg"],
                body: .init(bytes: Array("this is not an image".utf8))
            ) { resp in
                #expect(resp.status == .badRequest)   // CGImageSource デコード不可 → 400
            }
        }
    }

    @Test func putCoverImageEmptyBodyIsBadRequest() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImg3", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(lib)
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/cover-image",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "image/jpeg"],
                body: .init(bytes: [])
            ) { resp in
                #expect(resp.status == .badRequest)
            }
        }
    }

    /// 64x64 の単色画像を ImageIO で指定の形式（`public.png`・`public.jpeg`）に書き出す。
    private func encodedImage(type: String, width: Int = 64, height: Int = 64) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, type as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// PNG の署名と IHDR・IEND だけ（画素のデータが無い）。ImageIO は開けるが画像を作れない。
    private func headerOnlyPNG() -> Data {
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var c: UInt32 = 0xFFFF_FFFF
            for b in bytes {
                c ^= UInt32(b)
                for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 }
            }
            return ~c
        }
        func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            return be32(UInt32(body.count)) + typed + be32(crc32(typed))
        }
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes += chunk("IHDR", be32(64) + be32(64) + [8, 2, 0, 0, 0])
        bytes += chunk("IEND", [])
        return Data(bytes)
    }

    /// PUT して状態コードを返す。
    private func putCover(_ app: some ApplicationProtocol, lib: ServedLibrary, bookID: Int, body: Data) async throws -> HTTPResponse.Status {
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover-image",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/octet-stream"],
                body: .init(bytes: Array(body))
            ) { resp in
                resp.status
            }
        }
    }

    private func storedCover(_ lib: ServedLibrary, bookID: Int) throws -> Data {
        try Data(contentsOf: lib.bundleURL
            .appendingPathComponent("Thumbnails/\(bookID)")
            .appendingPathComponent("thumbnail.jpg"))
    }

    /// 小さな PNG でも JPEG に書き直して保存する。
    @Test func smallPNGCoverIsStoredAsJPEG() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImgPNG", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let status = try await putCover(makeApp(lib), lib: lib, bookID: 1, body: encodedImage(type: "public.png"))
        #expect(status == .ok)
        let stored = try storedCover(lib, bookID: 1)
        #expect(Array(stored.prefix(3)) == [0xFF, 0xD8, 0xFF])
    }

    /// 小さな画像の後ろに余分なバイトが付いていても、保存するのは書き直した画像だけ。
    @Test func paddedSmallImageIsShrunk() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImgPad", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        var body = encodedImage(type: "public.jpeg")
        body.append(Data(repeating: 0x41, count: 1024 * 1024))
        let status = try await putCover(makeApp(lib), lib: lib, bookID: 1, body: body)
        #expect(status == .ok)
        let stored = try storedCover(lib, bookID: 1)
        #expect(stored.count < 100 * 1024)
        #expect(Array(stored.prefix(3)) == [0xFF, 0xD8, 0xFF])
    }

    /// 開けても画像を作れない本文は 400 で、表紙は変わらない。
    @Test func undecodableCoverIsRejected() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImgUndec", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let before = try fixture.db.fetchBook(id: 1)?.coverImageName
        let status = try await putCover(makeApp(lib), lib: lib, bookID: 1, body: headerOnlyPNG())
        #expect(status == .badRequest)
        let thumb = lib.bundleURL.appendingPathComponent("Thumbnails/1").appendingPathComponent("thumbnail.jpg")
        #expect(!FileManager.default.fileExists(atPath: thumb.path))
        #expect(try fixture.db.fetchBook(id: 1)?.coverImageName == before)
    }

    /// 画像の枠は 1 つ、待ち時間は 0、画素数の上限は `coverPixels` の口。
    private func makeApp(_ lib: ServedLibrary, coverPixels: Int) -> (some ApplicationProtocol, RequestLoadControl) {
        var limits = RequestLimits()
        limits.maxWait = .zero
        limits.imageWorkers = 1
        limits.coverPixels = coverPixels
        let control = RequestLoadControl(limits: limits)
        let app = LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W"),
                                    dataSource: StaticLibraryDataSource(libraries: [lib]),
                                    loadControl: control).buildApplication()
        return (app, control)
    }

    /// 画素数は見出しだけで確かめる。多すぎる画像は並ばず・解かずに断り、表紙は変わらない。
    @Test func tooManyPixelsAreRefusedBeforeDecoding() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImgPixels", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let image = try CoverSpecimen.jpeg(width: 16, height: 16)
        let (app, control) = makeApp(lib, coverPixels: 255)
        let headers: HTTPFields = [.authorization: "Bearer W", .contentType: "image/jpeg", .acceptLanguage: "en"]
        try await app.test(.router) { client in
            // The only slot is taken, so nothing could be decoded here.
            try await control.images.withSlot(lane: "images", principal: "holder", deadline: .now) {
                try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/books/1/cover-image", method: .put,
                                         headers: headers, body: .init(bytes: image)) { response in
                    #expect(response.status == .contentTooLarge)
                    #expect(response.headers[.retryAfter] == nil)
                    let body = try JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
                    #expect(body.error.code == "image_too_large")
                    #expect(body.error.message == "The image has too many pixels.")
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: coverURL(bundleURL: lib.bundleURL, bookID: 1).path))
        #expect(try fixture.db.fetchBook(id: 1)?.coverImageName == nil)
    }

    /// ちょうど上限の画素数は通り、表紙が書かれる。
    @Test func pixelsAtTheLimitAreAccepted() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImgLimit", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let (app, _) = makeApp(lib, coverPixels: 256)
        let status = try await putCover(app, lib: lib, bookID: 1, body: try CoverSpecimen.jpeg(width: 16, height: 16))
        #expect(status == .ok)
        #expect(Array(try storedCover(lib, bookID: 1).prefix(3)) == [0xFF, 0xD8, 0xFF])
        #expect(try fixture.db.fetchBook(id: 1)?.coverImageName == "@external")
    }

    /// PDF は画素数を読めないので、描けるものでも、並ばず・解かずに 400 で断る。表紙も行も変わらない。
    @Test func pdfIsRefusedBeforeDecoding() async throws {
        let fixture = try TestLibraryFixture(name: "CoverImgPDF", bookCount: 1)
        defer { fixture.cleanup() }
        try fixture.addLargeCover(bookID: 1)
        let lib = fixture.servedLibrary()
        let cover = try storedCover(lib, bookID: 1)
        let row = try fixture.db.fetchBook(id: 1)

        let pdf = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 100, height: 100)
        let consumer = try #require(CGDataConsumer(data: pdf))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &page, nil))
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 10, y: 10, width: 50, height: 50))
        context.endPDFPage()
        context.closePDF()
        #expect(CoverJPEG.fromImageData(pdf as Data, maxPixelSize: 100) != nil, "the page can be drawn")

        let (app, control) = makeApp(lib, coverPixels: RequestLimits().coverPixels)
        // The only slot is taken, so nothing could be decoded here.
        let status = try await control.images.withSlot(lane: "images", principal: "holder", deadline: .now) {
            try await putCover(app, lib: lib, bookID: 1, body: pdf as Data)
        }
        #expect(status == .badRequest)
        #expect(try storedCover(lib, bookID: 1) == cover)
        #expect(try fixture.db.fetchBook(id: 1) == row)
    }
}
