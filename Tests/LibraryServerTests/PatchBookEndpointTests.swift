// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
@testable import LibraryServer

@Suite("PATCH /books/:id endpoint")
struct PatchBookEndpointTests {
    // MARK: - helpers

    /// R=read token, W=write(edit) token のサーバを返す。
    private func makeApp(fixture: TestLibraryFixture, editToken: String? = "W") -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: editToken),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()])
        ).buildApplication()
    }

    private func decodeDetail(_ buffer: ByteBuffer) throws -> BookDetailDTO {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BookDetailDTO.self, from: Data(buffer: buffer))
    }

    // MARK: - 正常系

    /// W トークンで PATCH → 200、タイトルが更新され、後続の GET /detail でも反映される。
    @Test func patchWithWriteTokenUpdatesTitle() async throws {
        let fixture = try TestLibraryFixture(name: "Patch1", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            // PATCH でタイトル更新
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1",
                method: .patch,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(string: #"{"title":"NEW","clearSeries":false,"clearVolume":false,"clearPageDirection":false}"#)
            ) { response in
                #expect(response.status == .ok)
                let detail = try decodeDetail(response.body)
                #expect(detail.title == "NEW")
            }
            // 後続 GET /detail でも反映を確認
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/detail",
                method: .get,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let detail = try decodeDetail(response.body)
                #expect(detail.title == "NEW")
            }
        }
    }

    /// G16 A2: PATCH 応答の previous に、変更フィールドの更新前の値が入る（undo 用 pre-image）。
    /// Book 1 は fixture 生成時 rating = 1 % 6 = 1, title = "Book 1"。rating→5, title→"NEW" に変更。
    @Test func patchResponseIncludesPreviousValuesForChangedFields() async throws {
        let fixture = try TestLibraryFixture(name: "Patch5", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1",
                method: .patch,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(string: #"{"title":"NEW","rating":5,"clearSeries":false,"clearVolume":false,"clearPageDirection":false}"#)
            ) { response in
                #expect(response.status == .ok)
                let detail = try decodeDetail(response.body)
                #expect(detail.title == "NEW")
                #expect(detail.rating == 5)
                let previous = try #require(detail.previous)
                #expect(previous.title == "Book 1")
                #expect(previous.rating == 1)
                // 変更していないフィールドは previous でも nil のまま。
                #expect(previous.author == nil)
                #expect(previous.memo == nil)
            }
        }
    }

    /// G16 A2 fix: clear* フラグでの CLEAR も previous に旧値を残す（undo で復元可能にする）。
    /// Book 1 は fixture 生成時 series = "S"。clearSeries=true で series を nil 化 → previous.series は
    /// クリア前の "S" のままであることを確認する（dto.series 自体は nil のまま=SET ではなく CLEAR 経由）。
    @Test func patchResponseIncludesPreviousValueForClearedField() async throws {
        let fixture = try TestLibraryFixture(name: "Patch6", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1",
                method: .patch,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: .init(string: #"{"clearSeries":true,"clearVolume":false,"clearPageDirection":false}"#)
            ) { response in
                #expect(response.status == .ok)
                let detail = try decodeDetail(response.body)
                // series は CLEAR 経由で nil 化されている。
                #expect(detail.series == nil)
                let previous = try #require(detail.previous)
                // previous.series にクリア前の値が残っていること（undo の逆パッチが復元できる）。
                #expect(previous.series == "S")
            }
        }
    }

    // MARK: - 権限制限

    /// R トークンで PATCH → 403、DB は変更されない（旧タイトルのまま）。
    @Test func patchWithReadTokenForbidden() async throws {
        let fixture = try TestLibraryFixture(name: "Patch2", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        // 元のタイトルを取得しておく
        let originalTitle = try fixture.db.fetchBook(id: 1)?.title ?? ""
        try await app.test(.router) { client in
            // R トークンで PATCH → 403
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1",
                method: .patch,
                headers: [.authorization: "Bearer R", .contentType: "application/json"],
                body: .init(string: #"{"title":"SHOULD_NOT_CHANGE","clearSeries":false,"clearVolume":false,"clearPageDirection":false}"#)
            ) { response in
                #expect(response.status == .forbidden)
            }
            // GET /detail でタイトルが変わっていないことを確認
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/detail",
                method: .get,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let detail = try decodeDetail(response.body)
                #expect(detail.title == originalTitle)
            }
        }
    }

    /// editToken が nil（サーバが RW トークンを持たない）→ R トークンで PATCH → 403。
    @Test func patchWithoutEditTokenForbidden() async throws {
        let fixture = try TestLibraryFixture(name: "Patch3", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        // editToken を nil に設定したサーバ
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: nil),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1",
                method: .patch,
                headers: [.authorization: "Bearer R", .contentType: "application/json"],
                body: .init(string: #"{"title":"NEW","clearSeries":false,"clearVolume":false,"clearPageDirection":false}"#)
            ) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    // MARK: - リグレッション

    /// R トークンで /progress は引き続き書き込み可能（PATCH RW-gate のリグレッションなし）。
    @Test func progressStillWorksWithReadToken() async throws {
        let fixture = try TestLibraryFixture(name: "Patch4", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books/1/progress",
                method: .post,
                headers: [.authorization: "Bearer R", .contentType: "application/json"],
                body: .init(string: #"{"page":5}"#)
            ) { response in
                #expect(response.status == .ok)
            }
        }
        // DB でも lastPage が更新されていることを確認
        #expect(try fixture.db.loadViewerState(bookID: 1).lastPage == 5)
    }

    // MARK: - G16 Codex Medium: 同時 PATCH の pre-image 直列化

    /// 同じ本への 2 件の PATCH がほぼ同時に届いても、両方の応答が「更新前オリジナル値」を
    /// pre-image（previous）として二重に握ってしまわない（lost update 防止）。
    /// どちらが先に着くかは非決定だが、正しく直列化されていれば「両方とも previous がオリジナルの
    /// まま」にはならない（先着した方だけがオリジナルを見て、後着した方は先着の更新結果を見る）。
    /// 直列化が無いと、両方が resolveBook で同じ更新前 row を読んで previous に握ってしまい得る。
    @Test func concurrentPatchesToSameBookSerializePreImage() async throws {
        let fixture = try TestLibraryFixture(name: "PatchConcurrent", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let originalTitle = try #require(try fixture.db.fetchBook(id: 1)?.title)
        let app = LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [lib])
        ).buildApplication()

        nonisolated(unsafe) var previous1: BookPatchDTO?
        nonisolated(unsafe) var previous2: BookPatchDTO?
        try await app.test(.router) { client in
            async let t1: Void = {
                try await client.execute(
                    uri: "/api/v1/libraries/\(lib.uuid)/books/1", method: .patch,
                    headers: [.authorization: "Bearer W", .contentType: "application/json"],
                    body: .init(string: #"{"title":"A","clearSeries":false,"clearVolume":false,"clearPageDirection":false}"#)
                ) { response in
                    #expect(response.status == .ok)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    previous1 = try decoder.decode(BookDetailDTO.self, from: Data(buffer: response.body)).previous
                }
            }()
            async let t2: Void = {
                try await client.execute(
                    uri: "/api/v1/libraries/\(lib.uuid)/books/1", method: .patch,
                    headers: [.authorization: "Bearer W", .contentType: "application/json"],
                    body: .init(string: #"{"title":"B","clearSeries":false,"clearVolume":false,"clearPageDirection":false}"#)
                ) { response in
                    #expect(response.status == .ok)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    previous2 = try decoder.decode(BookDetailDTO.self, from: Data(buffer: response.body)).previous
                }
            }()
            _ = try await (t1, t2)
        }
        let p1 = try #require(previous1)
        let p2 = try #require(previous2)
        // lost update の兆候: 両方が「オリジナルのまま」を pre-image に握っている。
        #expect(!(p1.title == originalTitle && p2.title == originalTitle))
        // どちらか一方は必ずオリジナルを見ている（先着した方）。
        #expect(p1.title == originalTitle || p2.title == originalTitle)
        // 最終値は両方の更新のうちどちらか（両方の PATCH が実際に適用されている）。
        let finalTitle = try fixture.db.fetchBook(id: 1)?.title
        #expect(finalTitle == "A" || finalTitle == "B")
    }

    // MARK: - 文字の長さの上限

    private static let shortColumns = [
        "title", "author", "genre", "series", "neta", "keywordA", "keywordB", "keywordC",
    ]

    private func value(of field: String, in row: BookRow) -> String? {
        switch field {
        case "title": row.title
        case "author": row.author
        case "genre": row.genre
        case "series": row.series
        case "neta": row.neta
        case "keywordA": row.keywordA
        case "keywordB": row.keywordB
        case "keywordC": row.keywordC
        default: row.memo
        }
    }

    /// `fields` だけを送る PATCH の状態を確かめる。400 なら code と文も確かめる。
    private func expectPatch(_ status: HTTPResponse.Status, _ client: some TestClientProtocol, _ uuid: String,
                             _ fields: [String: Any], limit: Int = 1_000,
                             sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var body = fields
        for flag in ["clearSeries", "clearVolume", "clearPageDirection"] where body[flag] == nil { body[flag] = false }
        try await client.execute(
            uri: "/api/v1/libraries/\(uuid)/books/1", method: .patch,
            headers: [.authorization: "Bearer W", .contentType: "application/json", .acceptLanguage: "en"],
            body: .init(bytes: Array(try JSONSerialization.data(withJSONObject: body)))
        ) { response in
            #expect(response.status == status, sourceLocation: sourceLocation)
            guard status == .badRequest else { return }
            let refusal = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
            #expect(refusal == SearchQueryErrorBody(
                message: "The text is too long (limit: \(limit) characters).", code: "value_too_long"),
                sourceLocation: sourceLocation)
        }
    }

    @Test(arguments: shortColumns) func shortFieldLimit(field: String) async throws {
        let fixture = try TestLibraryFixture(name: "ShortText", bookCount: 1)
        defer { fixture.cleanup() }
        let uuid = fixture.servedLibrary().uuid
        let before = try #require(try fixture.db.fetchBook(id: 1))
        try await makeApp(fixture: fixture).test(.router) { client in
            // The other field in the same request is not written either.
            let tooLong: [String: Any] = [field: String(repeating: "あ", count: 1_001), "rating": 5]
            try await expectPatch(.badRequest, client, uuid, tooLong)
            let refused = try #require(try fixture.db.fetchBook(id: 1))
            #expect(value(of: field, in: refused) == value(of: field, in: before))
            #expect(refused.rating == before.rating)

            let longest = String(repeating: "あ", count: 1_000)
            try await expectPatch(.ok, client, uuid, [field: longest])
            let accepted = try #require(try fixture.db.fetchBook(id: 1))
            #expect(value(of: field, in: accepted) == longest)
        }
    }

    @Test func memoLimit() async throws {
        let fixture = try TestLibraryFixture(name: "MemoText", bookCount: 1)
        defer { fixture.cleanup() }
        let uuid = fixture.servedLibrary().uuid
        let before = try fixture.db.fetchBook(id: 1)?.memo
        try await makeApp(fixture: fixture).test(.router) { client in
            let tooLong = String(repeating: "あ", count: 10_001)
            try await expectPatch(.badRequest, client, uuid, ["memo": tooLong], limit: 10_000)
            #expect(try fixture.db.fetchBook(id: 1)?.memo == before)
            let longest = String(repeating: "あ", count: 10_000)
            try await expectPatch(.ok, client, uuid, ["memo": longest])
            #expect(try fixture.db.fetchBook(id: 1)?.memo == longest)
        }
    }

    /// 数えるのは、保存する形にそろえた後の Unicode スカラー。
    @Test func countsUnicodeScalars() async throws {
        let fixture = try TestLibraryFixture(name: "Scalars", bookCount: 1)
        defer { fixture.cleanup() }
        let uuid = fixture.servedLibrary().uuid
        let decomposed = String(repeating: "か\u{3099}", count: 1_000)
        #expect(decomposed.unicodeScalars.count == 2_000)
        #expect(decomposed.precomposedStringWithCanonicalMapping.unicodeScalars.count == 1_000)
        let combining = "x" + String(repeating: "\u{0301}", count: 1_000)
        #expect(combining.count == 1)
        #expect(combining.precomposedStringWithCanonicalMapping.unicodeScalars.count == 1_001)
        let longest = String(repeating: "あ", count: 1_000)
        let half = String(repeating: "あ", count: 499)

        try await makeApp(fixture: fixture).test(.router) { client in
            try await expectPatch(.ok, client, uuid, ["title": decomposed])
            try await expectPatch(.badRequest, client, uuid, ["author": combining])
            // The title is stored without surrounding spaces; the series and the memo keep them.
            try await expectPatch(.ok, client, uuid, ["title": "  \(longest)  "])
            try await expectPatch(.badRequest, client, uuid, ["series": "\(longest) "])
            try await expectPatch(.badRequest, client, uuid, ["memo": String(repeating: "あ", count: 10_000) + " "],
                                  limit: 10_000)
            // A list is counted with its separators in the stored form: 499 + 2 + 499, then 499 + 2 + 500.
            try await expectPatch(.ok, client, uuid, ["genre": "\(half)  ,   \(half) , "])
            #expect(try fixture.db.fetchBook(id: 1)?.genre == "\(half), \(half)")
            try await expectPatch(.badRequest, client, uuid, ["neta": "\(half),\(half)あ"])
        }
    }

    @Test func existingLongMemoStaysEditable() async throws {
        let fixture = try TestLibraryFixture(name: "LongMemo", bookCount: 1)
        defer { fixture.cleanup() }
        let uuid = fixture.servedLibrary().uuid
        @Sendable func memo(_ count: Int) -> String { String(repeating: "あ", count: count) }
        try fixture.db.write { try $0.execute(sql: "UPDATE book SET memo = ? WHERE id = 1", arguments: [memo(12_000)]) }

        try await makeApp(fixture: fixture).test(.router) { client in
            try await expectPatch(.ok, client, uuid, ["rating": 4])
            try await expectPatch(.badRequest, client, uuid, ["memo": memo(12_001)], limit: 10_000)
            try await expectPatch(.ok, client, uuid, ["memo": memo(12_000)])
            #expect(try fixture.db.fetchBook(id: 1)?.memo == memo(12_000))
            try await expectPatch(.ok, client, uuid, ["memo": memo(11_000)])
            // The shorter text is now the one to compare with.
            try await expectPatch(.badRequest, client, uuid, ["memo": memo(12_000)], limit: 10_000)
        }
        let row = try #require(try fixture.db.fetchBook(id: 1))
        #expect(row.memo == memo(11_000))
        #expect(row.rating == 4)
    }

    /// 区切りのそろっていない長い値を同じまま送り直しても、そろえた分だけ伸びたとは見ない。
    @Test func existingLongListCanBeSentBack() async throws {
        let fixture = try TestLibraryFixture(name: "LongList", bookCount: 1)
        defer { fixture.cleanup() }
        let uuid = fixture.servedLibrary().uuid
        let stored = (0..<400).map { "作者\($0)" }.joined(separator: ",")
        try fixture.db.write { try $0.execute(sql: "UPDATE book SET author = ? WHERE id = 1", arguments: [stored]) }
        try await makeApp(fixture: fixture).test(.router) { client in
            try await expectPatch(.ok, client, uuid, ["author": stored])
            try await expectPatch(.badRequest, client, uuid, ["author": stored + "あ"])
        }
    }

    /// 消す指定のあるシリーズは、一緒に送られた値を保存しないので数えない。
    @Test func clearedSeriesIsNotCounted() async throws {
        let fixture = try TestLibraryFixture(name: "ClearSeries", bookCount: 1)
        defer { fixture.cleanup() }
        let uuid = fixture.servedLibrary().uuid
        try await makeApp(fixture: fixture).test(.router) { client in
            let fields: [String: Any] = ["series": String(repeating: "あ", count: 1_001), "clearSeries": true]
            try await expectPatch(.ok, client, uuid, fields)
        }
        #expect(try fixture.db.fetchBook(id: 1)?.series == nil)
    }
}
