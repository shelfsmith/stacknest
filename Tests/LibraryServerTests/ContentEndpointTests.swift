// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import AppCore
@testable import LibraryServer

@Suite("Cover & manifest endpoints")
struct ContentEndpointTests {
    /// fixture: 実在 zip（PDF 5 ページ入り）を path に持つ本 1 冊 + 表紙 JPEG を Thumbnails に配置。
    private func makeContentApp() throws -> (TestLibraryFixture, some ApplicationProtocol, String, Int) {
        let fixture = try TestLibraryFixture(name: "C", bookCount: 0)
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        try fixture.addCover(bookID: bookID)   // 実規約: Thumbnails/<id>/thumbnail.jpg
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        return (fixture, app, lib.uuid, bookID)
    }

    @Test func coverReturnsJPEGWithETagAndImmutable() async throws {
        let (fixture, app, uuid, bookID) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            var etag = ""
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                #expect(Data(buffer: response.body).prefix(2) == Data([0xFF, 0xD8]))
                etag = response.headers[.eTag] ?? ""
                #expect(!etag.isEmpty)
                #expect(response.headers[.cacheControl]?.contains("immutable") == true)
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk", .ifNoneMatch: etag]
            ) { response in
                #expect(response.status == .notModified)
            }
        }
    }

    /// 表紙は `?token=` クエリだけ（ヘッダ無し）では返さない（401）。
    @Test func coverRejectsTokenQueryWithoutHeader() async throws {
        let (fixture, app, uuid, bookID) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover?token=tk", method: .get
            ) { response in
                #expect(response.status == .unauthorized)
            }
        }
    }

    /// 誤った `?token=` クエリ（ヘッダ無し）は 401。
    @Test func coverRejectsWrongTokenQuery() async throws {
        let (fixture, app, uuid, bookID) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover?token=wrong", method: .get
            ) { response in
                #expect(response.status == .unauthorized)
            }
        }
    }

    /// ロック庫の表紙: 書庫の鍵は `X-Library-Token` ヘッダで受け、`?lt=` クエリは読まない（403）。
    @Test func lockedCoverNeedsLibraryTokenHeader() async throws {
        let fixture = try TestLibraryFixture(
            name: "LC", bookCount: 0, locked: true, password: "pw123")
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        try fixture.addCover(bookID: bookID)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            // 書庫の鍵なし → 403（ロック庫）
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .forbidden)
            }
            // unlock してライブラリトークン取得
            var libraryToken = ""
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/unlock", method: .post,
                headers: [.authorization: "Bearer tk", .contentType: "application/json"],
                body: .init(string: #"{"password":"pw123"}"#)
            ) { response in
                struct R: Decodable { let libraryToken: String }
                libraryToken = try JSONDecoder().decode(
                    R.self, from: Data(buffer: response.body)).libraryToken
            }
            // `?lt=` クエリだけ → 403（クエリの書庫の鍵は読まない）
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover?lt=\(libraryToken)", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.init("X-Library-Locked")!] == "1")
            }
            // `X-Library-Token` ヘッダ → 200
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk", .init("X-Library-Token")!: libraryToken]
            ) { response in
                #expect(response.status == .ok)
            }
        }
    }

    @Test func coverMissingIs404() async throws {
        let fixture = try TestLibraryFixture(name: "NC", bookCount: 1)   // Thumbnails 未配置の本
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test func manifestReportsPageCountDirectionFormat() async throws {
        let (fixture, app, uuid, bookID) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/manifest", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                struct M: Decodable { let pageCount: Int; let format: String; let etag: String }
                let m = try JSONDecoder().decode(M.self, from: Data(buffer: response.body))
                #expect(m.pageCount == 5)
                #expect(m.format == "archive")
                #expect(!m.etag.isEmpty)
            }
        }
    }

    /// pageDirection 未設定の本では config.defaultPageDirection が manifest.direction に反映される（4.1c）。
    /// .leftToRight 注入 → "ltr"、.rightToLeft 注入 → "rtl" を検証する。
    @Test func manifestUsesInjectedDefaultDirectionWhenBookHasNone() async throws {
        // pageDirection 未設定の本（addRealBook は BookRecord.pageDirection=nil で insert）
        let fixtureLtr = try TestLibraryFixture(name: "DirLtr", bookCount: 0)
        defer { fixtureLtr.cleanup() }
        let bookIDLtr = try fixtureLtr.addRealBook(zipFixtureNamed: "pdf-only")
        let libLtr = fixtureLtr.servedLibrary()
        let appLtr = LibraryServerCore(
            config: .init(port: 0, token: "tk", defaultPageDirection: .leftToRight),
            dataSource: StaticLibraryDataSource(libraries: [libLtr])
        ).buildApplication()
        try await appLtr.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(libLtr.uuid)/books/\(bookIDLtr)/manifest", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                struct M: Decodable { let direction: String }
                let m = try JSONDecoder().decode(M.self, from: Data(buffer: response.body))
                #expect(m.direction == "ltr")  // defaultPageDirection: .leftToRight が反映される
            }
        }

        let fixtureRtl = try TestLibraryFixture(name: "DirRtl", bookCount: 0)
        defer { fixtureRtl.cleanup() }
        let bookIDRtl = try fixtureRtl.addRealBook(zipFixtureNamed: "pdf-only")
        let libRtl = fixtureRtl.servedLibrary()
        let appRtl = LibraryServerCore(
            config: .init(port: 0, token: "tk", defaultPageDirection: .rightToLeft),
            dataSource: StaticLibraryDataSource(libraries: [libRtl])
        ).buildApplication()
        try await appRtl.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(libRtl.uuid)/books/\(bookIDRtl)/manifest", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                struct M: Decodable { let direction: String }
                let m = try JSONDecoder().decode(M.self, from: Data(buffer: response.body))
                #expect(m.direction == "rtl")  // defaultPageDirection: .rightToLeft が反映される
            }
        }
    }

    /// 存在しない book id は 404（resolveBook の写像確認）。
    @Test func manifestUnknownBookIs404() async throws {
        let (fixture, app, uuid, _) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/9999/manifest", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    /// フォルダ本（G9b archive モード）が relink を経由した後でも、manifest（pageCount）と
    /// pages/:n（実データ）が食い違わないことの E2E 検証（実機 smoke id=19 で再現した回帰の再発防止）。
    /// relinkBook はアーカイブファイル向けに file_mtime/file_size を無条件で書き込むため、
    /// フォルダ本がこれを一度でも経由すると effectiveFileStat の「両方揃っていれば stored 値を使う」
    /// ショートカットに永久に吸い込まれ、以後ディレクトリへ子ファイルを追加しても
    /// BookContentCache の basis が変わらず、manifest だけが新しい pageCount を報告して
    /// pages/:n は古いエントリ数のまま 404 を返し続ける、という食い違いが起きていた。
    /// このテストが判別できるのは (1)「effectiveFileStat がディレクトリでは stored 値を無視して
    /// 常に live stat する」だけ。(1) を元に戻すと 4 枚目追加後の pages/3 が 404 のままで FAIL する。
    /// (2)「manifest が pages と同じ BookContentCache を経由する」は**このテストでは判別できない**
    /// （APFS ではディレクトリの size 属性がエントリ数の増減で即座に変わるため、(1) だけで basis が
    /// 動いて両エンドポイントが一致してしまう。実測: (2) を戻しても本 suite は全 pass）。
    /// (2) は将来 basis 判定が退行したときの保険と、manifest ごとの全アーカイブ走査
    /// （listImageEntries）を無くす性能上の意味で入れている。
    @Test func manifestAndPagesAgreeForRelinkedFolderBookAfterChildAdded() async throws {
        let fixture = try TestLibraryFixture(name: "FolderRelink", bookCount: 0)
        defer { fixture.cleanup() }
        let (bookID, dirURL) = try fixture.addFolderBook(imageCount: 3)
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            // 1) import 直後（file_mtime/file_size は NULL）: manifest/pages とも 3 ページ。
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/manifest", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                struct M: Decodable { let pageCount: Int }
                let m = try JSONDecoder().decode(M.self, from: Data(buffer: response.body))
                #expect(m.pageCount == 3)
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/2", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
            }

            // 2) relink をシミュレート: フォルダ本の path を自分自身へ relink し、
            //    file_mtime/file_size を（G4d 層1 の実挙動どおり）無条件で埋めさせる。
            try fixture.db.relinkBook(id: bookID, newPath: dirURL.path)

            // 3) 直下へ4枚目を追加し、ディレクトリ mtime を明示的に進める
            //    （実運用ではファイル追加そのものが OS 側で mtime を進める）。
            try fixture.addImageToFolderBook(
                dirURL: dirURL, name: "page3.jpg", bumpMtimeTo: 3_000_000)

            // 4) manifest は 4 ページを報告し、pages/3（新規ページ）も 200 を返さねばならない。
            //    修正前は pages/3 が 404 になっていた（manifest だけが増分を認識・pages は凍結）。
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/manifest", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                struct M: Decodable { let pageCount: Int }
                let m = try JSONDecoder().decode(M.self, from: Data(buffer: response.body))
                #expect(m.pageCount == 4)
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/3", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
            }
        }
    }

    /// cover の ETag は thumbnail.jpg 自身の mtime+size 由来（原本ではなく表紙の変化を追跡）。
    /// 単一 app.test ブロック内で 2 リクエストを実行する（既存 coverReturnsJPEG... と同様 —
    /// 別ブロックに分けると #expect が var をキャプチャして SendableClosureCaptures エラーになる）。
    @Test func coverETagTracksThumbnailFile() async throws {
        let (fixture, app, uuid, bookID) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            var etag1 = ""
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in etag1 = response.headers[.eTag] ?? "" }
            // 表紙を書き換え（サイズ変更で mtime+size が変わる）
            try fixture.rewriteCover(bookID: bookID)
            let previousETag = etag1
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.headers[.eTag] != nil)
                #expect(response.headers[.eTag] != previousETag)
            }
        }
    }

    /// ロック庫は X-Library-Token なしでは cover も 403（LibraryResolver ゲート共用の確認）。
    @Test func lockedLibraryCoverRequiresLibraryToken() async throws {
        let fixture = try TestLibraryFixture(name: "LK", bookCount: 0, locked: true, password: "pw")
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        try fixture.addCover(bookID: bookID)
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    /// 表紙も ?maxw= で縮小され、ETag に幅が織り込まれて原寸版と別キャッシュキーになる。
    /// 1x1 の addCover は縮小が起きないため、200x200 の addLargeCover を使う（maxw=32 で確実に縮小）。
    @Test func coverHonorsMaxwWithDistinctETag() async throws {
        let fixture = try TestLibraryFixture(name: "CW", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        // 200x200 JPEG を配置（maxw=32 で確実に縮小される）
        try fixture.addLargeCover(bookID: bookID)
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk", transcoder: ImageIOTranscoder()),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            var fullETag = ""
            var fullBytes = 0
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { r in
                #expect(r.status == .ok)
                fullETag = r.headers[.eTag] ?? ""
                fullBytes = Data(buffer: r.body).count
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/cover?maxw=32", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { r in
                #expect(r.status == .ok)
                let etag = r.headers[.eTag] ?? ""
                #expect(etag.contains("w32"))
                #expect(etag != fullETag)
                #expect(Data(buffer: r.body).count < fullBytes)
            }
        }
    }

    /// Codex Finding 1: `?v=` が現在の版と一致するとき（今日通り）は immutable のまま。
    /// v が無いとき（旧クライアント）も today 通り immutable。
    @Test func coverStaysImmutableWhenVersionQueryMatchesOrIsAbsent() async throws {
        let (fixture, app, uuid, bookID) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            var currentVersion = ""
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.headers[.cacheControl]?.contains("immutable") == true)
                currentVersion = (response.headers[.eTag] ?? "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            // v が現在版と一致 → today 通り immutable（books.js coverURL の通常経路）。
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover?v=\(currentVersion)", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl]?.contains("immutable") == true)
            }
            // review follow-up Finding 3 (Minor): 実際の web リクエスト形は常に
            // `?maxw=320&v=...`（web/books.js:238 の coverURL）のように両方載る。v 単体しか
            // 検証していないと、maxw 込みの ETag と v を取り違えて比較する回帰（毎回 no-store＝
            // グリッドの表紙キャッシュ全損）を検知できない。maxw+v 同時指定でも current version と
            // 一致すれば immutable のままであることを確認する。
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover?maxw=320&v=\(currentVersion)", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl]?.contains("immutable") == true)
            }
        }
    }

    /// Codex Finding 1 の核心: `?v=` が現在の版と食い違う（relink/表紙差し替え後、クライアントが
    /// まだ古い版の URL を持っている状態）とき、サーバは正しい現在バイトを返す（404/409 にしない）
    /// が、Cache-Control は no-store にして、誤った版キーの下へ HTTP キャッシュにも
    /// クライアントの IndexedDB 等アプリ内キャッシュにも焼き付けさせてはならない。
    /// 修正前（`request.uri.queryParameters.get("v"` が LibraryServerCore.swift のどこにも
    /// 無かった状態）を再現するには cacheable 判定を外して常に true にすればよい——このテストは
    /// そのケースで確実に FAIL する（Cache-Control が immutable のまま返るため）。
    @Test func coverServesCurrentBytesButNoStoreWhenVersionQueryIsStale() async throws {
        let (fixture, app, uuid, bookID) = try makeContentApp()
        defer { fixture.cleanup() }
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(uuid)/books/\(bookID)/cover?v=stale-version-does-not-exist",
                method: .get, headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                #expect(Data(buffer: response.body).prefix(2) == Data([0xFF, 0xD8]))   // 正しい現在バイト
                #expect(response.headers[.cacheControl] == "no-store")
            }
        }
    }

    /// Codex Finding 1（pages 版）: relink 後、クライアントがまだ relink 前の版（v=A）を URL に
    /// 持ったまま `/pages/:n?v=A` を要求してきても、サーバは relink 後の正しい現在バイトを返す
    /// （404/409 にしない）が、Cache-Control は no-store にする——immutable のまま返すと、
    /// A の URL の下に B のバイトが焼き付き、後で A へ戻されたときに汚染された B のバイトが
    /// キャッシュから返る（本 Finding が防ぐ実害そのもの）。
    @Test func pagesServeCurrentBytesButNoStoreWhenVersionQueryIsStaleAfterRelink() async throws {
        let fixture = try TestLibraryFixture(name: "StaleV", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            var versionA = ""
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/manifest", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                struct M: Decodable { let etag: String }
                let m = try JSONDecoder().decode(M.self, from: Data(buffer: response.body))
                versionA = m.etag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            // v=A（現在版）と一致する間は today 通り immutable。
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/2?v=\(versionA)", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl]?.contains("immutable") == true)
            }
            // **実クライアントが必ず送る形**（maxw + v）でも immutable であること。
            // 比較対象を bookVersion（-pN / -w<n> を織り込む前）から etag（織り込み後）へ
            // 取り違えると、実運用の全ページ要求が no-store になり HTTP キャッシュ・IndexedDB・
            // RemotePageCache のすべてが効かなくなる。maxw 無しの上の assertion だけでは
            // その退行を検知できないため、cover 側と対称にここも張る（レビュー Important）。
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/2?maxw=32&v=\(versionA)",
                method: .get, headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl]?.contains("immutable") == true)
            }
            // 別の実ファイル（two_pages.zip・中身が変わる=版が変わる）へ relink。
            guard let twoSrc = Bundle.module.url(
                forResource: "two_pages", withExtension: "zip", subdirectory: "Fixtures"
            ) else { throw CocoaError(.fileNoSuchFile) }
            let dst = fixture.outsideDirectory.appendingPathComponent("relinked.zip")
            try FileManager.default.copyItem(at: twoSrc, to: dst)
            try fixture.db.relinkBook(id: bookID, newPath: dst.path)

            // クライアントはまだ古い v=A の URL でページを要求してくる（relink 直後、
            // manifest を再取得する前の実運用シナリオ）。
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/0?v=\(versionA)", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { response in
                #expect(response.status == .ok)          // 正しい現在（relink 後）バイトを返す
                #expect(response.headers[.cacheControl] == "no-store")   // 焼き付けない
            }
        }
    }

    /// ?maxw= を渡すと縮小されたバイトが返り、ETag に幅が織り込まれて原寸版と別キャッシュキーになる。
    @Test func pagesHonorMaxwWithDistinctETag() async throws {
        let fixture = try TestLibraryFixture(name: "MW", bookCount: 0)
        defer { fixture.cleanup() }
        let bookID = try fixture.addRealBook(zipFixtureNamed: "pdf-only")
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "tk", transcoder: ImageIOTranscoder()),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            var fullETag = ""
            var fullBytes = 0
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/2", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { r in
                #expect(r.status == .ok)
                fullETag = r.headers[.eTag] ?? ""
                fullBytes = Data(buffer: r.body).count
            }
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/\(bookID)/pages/2?maxw=32", method: .get,
                headers: [.authorization: "Bearer tk"]
            ) { r in
                #expect(r.status == .ok)
                let etag = r.headers[.eTag] ?? ""
                #expect(etag.contains("w32"))
                #expect(etag != fullETag)
                #expect(Data(buffer: r.body).count < fullBytes)
            }
        }
    }
}
