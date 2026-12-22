// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import LibraryStore
import StackroomFormat
@testable import LibraryServer

@Suite("Shelf API endpoint tests")
struct ShelfApiEndpointTests {
    // MARK: - helpers

    private func makeApp(fixture: TestLibraryFixture) -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W"),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()])
        ).buildApplication()
    }

    private func decodeShelf(_ buffer: ByteBuffer) throws -> ShelfDTO {
        try JSONDecoder().decode(ShelfDTO.self, from: Data(buffer: buffer))
    }

    private func decodeShelves(_ buffer: ByteBuffer) throws -> [ShelfDTO] {
        try JSONDecoder().decode([ShelfDTO].self, from: Data(buffer: buffer))
    }

    private func decodeConditions(_ buffer: ByteBuffer) throws -> SmartShelfConditions {
        try JSONDecoder().decode(SmartShelfConditions.self, from: Data(buffer: buffer))
    }

    private func decodeBookPage(_ buffer: ByteBuffer) throws -> BookPageDTO {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BookPageDTO.self, from: Data(buffer: buffer))
    }

    private func jsonBody<T: Encodable>(_ value: T) throws -> ByteBuffer {
        .init(bytes: Array(try JSONEncoder().encode(value)))
    }

    // MARK: - ① 手動棚の作成

    /// POST /shelves → 200・isSmart=false・DB に反映される。
    @Test func createManualShelf() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfCreate", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfCreateRequest(title: "My Shelf", isSmart: false))
            ) { response in
                #expect(response.status == .ok)
                let dto = try decodeShelf(response.body)
                #expect(dto.title == "My Shelf")
                #expect(dto.isSmart == false)
                #expect(dto.id > 0)
            }
        }

        // DB に反映されているか確認
        let shelves = try fixture.db.fetchAllShelves()
        #expect(shelves.contains { $0.title == "My Shelf" && !$0.isSmart })
    }

    // MARK: - ② スマート棚の作成

    /// isSmart=true かつ conditions なし → 400。
    @Test func createSmartShelfWithoutConditionsReturns400() async throws {
        let fixture = try TestLibraryFixture(name: "SmartNoCond", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfCreateRequest(title: "SmartX", isSmart: true, conditions: nil))
            ) { response in
                #expect(response.status == .badRequest)
            }
        }
    }

    /// isSmart=true かつ conditions あり → 200・isSmart=true。
    @Test func createSmartShelfWithConditions() async throws {
        let fixture = try TestLibraryFixture(name: "SmartWithCond", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        let cond = SmartShelfConditions(version: 1, match: .all, rules: [])
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfCreateRequest(title: "Smart", isSmart: true, conditions: cond))
            ) { response in
                #expect(response.status == .ok)
                let dto = try decodeShelf(response.body)
                #expect(dto.title == "Smart")
                #expect(dto.isSmart == true)
            }
        }
    }

    // MARK: - ③ 認可（R トークンで POST → 403）

    /// R トークンで POST /shelves → 403。
    @Test func createShelfWithReadTokenForbidden() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfForbidden", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves",
                method: .post,
                headers: [.authorization: "Bearer R", .contentType: "application/json"],
                body: try jsonBody(ShelfCreateRequest(title: "X", isSmart: false))
            ) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    // MARK: - ④ PATCH（更新）

    /// PATCH スマート棚の改名＋条件 any に変更 → 200。
    @Test func patchSmartShelfRenameAndUpdateConditions() async throws {
        let fixture = try TestLibraryFixture(name: "PatchSmart", bookCount: 0)
        defer { fixture.cleanup() }

        // スマート棚を事前作成
        let cond = SmartShelfConditions(version: 1, match: .all, rules: [])
        let shelfID = try fixture.db.createSmartShelf(title: "OldName", conditions: cond)

        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        let newCond = SmartShelfConditions(version: 1, match: .any, rules: [])
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(shelfID)",
                method: .patch,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfUpdateRequest(title: "NewName", conditions: newCond))
            ) { response in
                #expect(response.status == .ok)
                let dto = try decodeShelf(response.body)
                #expect(dto.title == "NewName")
                #expect(dto.isSmart == true)
            }
        }

        // DB で conditions が any に変わっていることを確認
        let updated = try fixture.db.fetchSmartShelfConditions(id: shelfID)
        #expect(updated?.match == .any)
    }

    /// PATCH 手動棚に conditions を送る → 409。
    @Test func patchManualShelfWithConditionsReturns409() async throws {
        let fixture = try TestLibraryFixture(name: "PatchManualCond", bookCount: 0)
        defer { fixture.cleanup() }

        let shelfID = try fixture.db.createUserShelf(title: "Manual")
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        let cond = SmartShelfConditions(version: 1, match: .all, rules: [])
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(shelfID)",
                method: .patch,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfUpdateRequest(title: nil, conditions: cond))
            ) { response in
                #expect(response.status == .conflict)
            }
        }
    }

    /// PATCH 不在 ID → 404。
    @Test func patchNonExistentShelfReturns404() async throws {
        let fixture = try TestLibraryFixture(name: "PatchNotFound", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/9999",
                method: .patch,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfUpdateRequest(title: "X"))
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    // MARK: - ⑤ DELETE

    /// DELETE 手動棚 → 204・DB から消える。
    @Test func deleteManualShelf() async throws {
        let fixture = try TestLibraryFixture(name: "DeleteShelf", bookCount: 0)
        defer { fixture.cleanup() }

        let shelfID = try fixture.db.createUserShelf(title: "ToDelete")
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(shelfID)",
                method: .delete,
                headers: [.authorization: "Bearer W"]
            ) { response in
                #expect(response.status == .noContent)
            }
        }

        // DB から消えていることを確認
        let shelves = try fixture.db.fetchAllShelves()
        #expect(!shelves.contains { $0.id == shelfID })
    }

    /// DELETE お気に入り棚 → 409（削除保護）。
    @Test func deleteFavoritesShelfReturns409() async throws {
        let fixture = try TestLibraryFixture(name: "DeleteFav", bookCount: 0)
        defer { fixture.cleanup() }

        let favID = try fixture.db.ensureFavoritesShelf()
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(favID)",
                method: .delete,
                headers: [.authorization: "Bearer W"]
            ) { response in
                #expect(response.status == .conflict)
            }
        }

        // お気に入り棚は DB に残っていること
        let shelves = try fixture.db.fetchAllShelves()
        #expect(shelves.contains { $0.id == favID })
    }

    // MARK: - ⑥ conditions GET / PUT

    /// GET conditions → 200・match=all。PUT で any に変更 → 200。手動棚への GET conditions → 409。
    @Test func conditionsGetAndPut() async throws {
        let fixture = try TestLibraryFixture(name: "Conditions", bookCount: 0)
        defer { fixture.cleanup() }

        let initCond = SmartShelfConditions(version: 1, match: .all, rules: [])
        let shelfID = try fixture.db.createSmartShelf(title: "Smart", conditions: initCond)
        let manualID = try fixture.db.createUserShelf(title: "Manual")

        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            // GET conditions → 200・match=all
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(shelfID)/conditions",
                method: .get,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let cond = try decodeConditions(response.body)
                #expect(cond.match == .all)
            }

            // PUT conditions に any を送信 → 200
            let newCond = SmartShelfConditions(version: 1, match: .any, rules: [])
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(shelfID)/conditions",
                method: .put,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(newCond)
            ) { response in
                #expect(response.status == .ok)
                let cond = try decodeConditions(response.body)
                #expect(cond.match == .any)
            }

            // 手動棚の GET conditions → 409
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(manualID)/conditions",
                method: .get,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .conflict)
            }
        }
    }

    // MARK: - ⑥-b G13/F1: listShelves が bookCount を返す

    /// GET /shelves → 手動棚/お気に入り棚は playlist 所属数、スマート棚は条件評価数が
    /// 各 ShelfDTO.bookCount に一致すること。
    @Test func listShelvesReturnsBookCounts() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfCounts", bookCount: 0)
        defer { fixture.cleanup() }

        // 3冊挿入
        let id1 = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "Book1", dateAdded: Date()))
        let id2 = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "Book2", dateAdded: Date()))
        let id3 = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "Book3", dateAdded: Date()))

        // 手動棚: 2冊所属
        let shelfID = try fixture.db.createUserShelf(title: "Manual")
        try fixture.db.appendBooksToShelf(playlistID: shelfID, bookIDs: [id1, id2])

        // お気に入り棚: 1冊所属
        let favID = try fixture.db.ensureFavoritesShelf()
        try fixture.db.appendBooksToShelf(playlistID: favID, bookIDs: [id3])

        // スマート棚: rating >= 0 で全冊(3冊)にマッチする条件
        let cond = SmartShelfConditions(
            version: 1, match: .all,
            rules: [SmartShelfRule(id: UUID(), field: .rating, op: .gte, value: .int(0))]
        )
        let smartID = try fixture.db.createSmartShelf(title: "Smart", conditions: cond)

        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves",
                method: .get,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let shelves = try decodeShelves(response.body)
                let manual = shelves.first { $0.id == shelfID }
                let favorites = shelves.first { $0.id == favID }
                let smart = shelves.first { $0.id == smartID }
                #expect(manual?.bookCount == 2)
                #expect(favorites?.bookCount == 1)
                #expect(smart?.bookCount == 3)
            }
        }
    }

    // MARK: - ⑦-new 追加テスト（Minor-4 / Nit-5 対応）

    /// PATCH お気に入り棚の改名 → 409（favorites は改名禁止）。
    @Test func patchFavoritesRenameReturns409() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfFavPatch", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let favID = try fixture.db.ensureFavoritesShelf()
        let app = makeApp(fixture: fixture)
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(favID)", method: .patch,
                                     headers: [.authorization: "Bearer W", .contentType: "application/json"],
                                     body: ByteBuffer(string: #"{"title":"改名禁止"}"#)) { res in
                #expect(res.status == .conflict)
            }
        }
    }

    /// 無トークンで POST /shelves → 401。
    @Test func noTokenReturns401() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfNoToken", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/shelves", method: .post,
                                     headers: [.contentType: "application/json"],
                                     body: ByteBuffer(string: #"{"title":"X","isSmart":false}"#)) { res in
                #expect(res.status == .unauthorized)
            }
        }
    }

    /// 手動棚に PUT conditions → 409（手動棚は conditions を持てない）。
    @Test func putConditionsOnManualReturns409() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfManualCond", bookCount: 1)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let manualID = try fixture.db.createUserShelf(title: "手動")
        let app = makeApp(fixture: fixture)
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(manualID)/conditions", method: .put,
                                     headers: [.authorization: "Bearer W", .contentType: "application/json"],
                                     body: ByteBuffer(string: #"{"version":1,"match":"all","rules":[]}"#)) { res in
                #expect(res.status == .conflict)
            }
        }
    }

    // MARK: - ⑦ membership（所属追加/除去）

    /// 追加 204 → GET /books?scope=shelf&scopeId=N で total=2 →
    /// 除去 204 → total=1 → スマート棚への所属操作=409。
    @Test func membershipAddAndRemove() async throws {
        let fixture = try TestLibraryFixture(name: "Membership", bookCount: 0)
        defer { fixture.cleanup() }

        // 2冊挿入
        let id1 = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "Book1", dateAdded: Date()))
        let id2 = try fixture.db.insertBookReturningID(BookRecord(id: 0, title: "Book2", dateAdded: Date()))

        // 手動棚とスマート棚を作成
        let shelfID = try fixture.db.createUserShelf(title: "Shelf")
        let smartCond = SmartShelfConditions(version: 1, match: .all, rules: [])
        let smartID = try fixture.db.createSmartShelf(title: "Smart", conditions: smartCond)

        let lib = fixture.servedLibrary()
        let app = makeApp(fixture: fixture)

        try await app.test(.router) { client in
            // 2冊を手動棚に追加 → 204
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(shelfID)/books",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfBooksRequest(bookIDs: [id1, id2]))
            ) { response in
                #expect(response.status == .noContent)
            }

            // GET /books?scope=shelf&scopeId=shelfID → total=2
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books?scope=shelf&scopeId=\(shelfID)",
                method: .get,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let page = try decodeBookPage(response.body)
                #expect(page.total == 2)
            }

            // 1冊を除去 → 204
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(shelfID)/books",
                method: .delete,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfBooksRequest(bookIDs: [id1]))
            ) { response in
                #expect(response.status == .noContent)
            }

            // GET /books?scope=shelf&scopeId=shelfID → total=1
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books?scope=shelf&scopeId=\(shelfID)",
                method: .get,
                headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let page = try decodeBookPage(response.body)
                #expect(page.total == 1)
            }

            // スマート棚への追加 → 409
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(smartID)/books",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfBooksRequest(bookIDs: [id2]))
            ) { response in
                #expect(response.status == .conflict)
            }

            // スマート棚からの除去 → 409
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/shelves/\(smartID)/books",
                method: .delete,
                headers: [.authorization: "Bearer W", .contentType: "application/json"],
                body: try jsonBody(ShelfBooksRequest(bookIDs: [id2]))
            ) { response in
                #expect(response.status == .conflict)
            }
        }
    }

    // MARK: - ⑧ 条件の数と棚の数の上限

    private static let editHeaders: HTTPFields = [
        .authorization: "Bearer W", .contentType: "application/json", .acceptLanguage: "en",
    ]

    /// どれかの本の評価に合う条件を `count` 個持つ（評価は 0〜5 なので、どの本も最初の 1 つに合う）。
    private func conditions(_ count: Int) -> SmartShelfConditions {
        SmartShelfConditions(version: 1, match: .any, rules: (0..<count).map {
            SmartShelfRule(id: UUID(), field: .rating, op: .gte, value: .int($0))
        })
    }

    private func expectRefusal(_ response: TestResponse, _ status: HTTPResponse.Status, code: String, message: String,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(response.status == status, sourceLocation: sourceLocation)
        let body = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
        #expect(body == SearchQueryErrorBody(message: message, code: code), sourceLocation: sourceLocation)
    }

    @Test func smartShelfConditionLimit() async throws {
        let fixture = try TestLibraryFixture(name: "ConditionLimit", bookCount: 0)
        defer { fixture.cleanup() }
        let base = "/api/v1/libraries/\(fixture.servedLibrary().uuid)/shelves"
        let original = conditions(1)
        let shelfID = try fixture.db.createSmartShelf(title: "Before", conditions: original)
        let message = "Too many smart shelf conditions (limit: 50)."

        try await makeApp(fixture: fixture).test(.router) { client in
            // One condition too many is refused on every route, and nothing is written.
            try await client.execute(
                uri: base, method: .post, headers: Self.editHeaders,
                body: try jsonBody(ShelfCreateRequest(title: "New", isSmart: true, conditions: conditions(51)))
            ) { expectRefusal($0, .badRequest, code: "too_many_conditions", message: message) }
            try await client.execute(
                uri: "\(base)/\(shelfID)/conditions", method: .put, headers: Self.editHeaders,
                body: try jsonBody(conditions(51))
            ) { expectRefusal($0, .badRequest, code: "too_many_conditions", message: message) }
            try await client.execute(
                uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                body: try jsonBody(ShelfUpdateRequest(title: "After", conditions: conditions(51)))
            ) { expectRefusal($0, .badRequest, code: "too_many_conditions", message: message) }
            #expect(try fixture.db.fetchAllShelves().map(\.title) == ["Before"])
            #expect(try fixture.db.fetchSmartShelfConditions(id: shelfID) == original)

            // The limit itself is accepted on every route.
            try await client.execute(
                uri: base, method: .post, headers: Self.editHeaders,
                body: try jsonBody(ShelfCreateRequest(title: "New", isSmart: true, conditions: conditions(50)))
            ) { #expect($0.status == .ok) }
            let viaPut = conditions(50)
            try await client.execute(
                uri: "\(base)/\(shelfID)/conditions", method: .put, headers: Self.editHeaders,
                body: try jsonBody(viaPut)
            ) { #expect($0.status == .ok) }
            #expect(try fixture.db.fetchSmartShelfConditions(id: shelfID) == viaPut)
            let viaPatch = conditions(50)
            try await client.execute(
                uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                body: try jsonBody(ShelfUpdateRequest(title: "After", conditions: viaPatch))
            ) { #expect($0.status == .ok) }
            #expect(try fixture.db.fetchSmartShelfConditions(id: shelfID) == viaPatch)
        }
    }

    /// 上限より多い条件を既に持つ棚は、数えることも改名もできる。条件の書き直しは上限までを求める。
    @Test func oversizedExistingShelfStillEvaluatesAndRenames() async throws {
        let fixture = try TestLibraryFixture(name: "OversizedShelf", bookCount: 3)
        defer { fixture.cleanup() }
        let base = "/api/v1/libraries/\(fixture.servedLibrary().uuid)/shelves"
        let stored = conditions(60)
        let shelfID = try fixture.db.createSmartShelf(title: "Before", conditions: stored)

        try await makeApp(fixture: fixture).test(.router) { client in
            try await client.execute(uri: base, method: .get, headers: Self.editHeaders) { response in
                #expect(response.status == .ok)
                let shelves = try decodeShelves(response.body)
                #expect(shelves.map(\.bookCount) == [3])
            }
            try await client.execute(
                uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                body: try jsonBody(ShelfUpdateRequest(title: "After"))
            ) { response in
                #expect(response.status == .ok)
                let shelf = try decodeShelf(response.body)
                #expect(shelf.title == "After")
            }
            try await client.execute(
                uri: "\(base)/\(shelfID)/conditions", method: .put, headers: Self.editHeaders,
                body: try jsonBody(conditions(55))
            ) {
                expectRefusal($0, .badRequest, code: "too_many_conditions",
                              message: "Too many smart shelf conditions (limit: 50).")
            }
        }
        #expect(try fixture.db.fetchSmartShelfConditions(id: shelfID) == stored)
    }

    @Test func shelfCountLimit() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfLimit", bookCount: 0)
        defer { fixture.cleanup() }
        let base = "/api/v1/libraries/\(fixture.servedLibrary().uuid)/shelves"
        // Imported shelves count too.
        try fixture.db.insertPlaylist(PlaylistRecord(title: "Imported", type: 0, items: [], conditions: nil))
        for i in 2...199 { _ = try fixture.db.createUserShelf(title: "Shelf \(i)") }
        let manual = try jsonBody(ShelfCreateRequest(title: "New", isSmart: false))
        let smart = try jsonBody(ShelfCreateRequest(title: "New", isSmart: true, conditions: conditions(1)))

        try await makeApp(fixture: fixture).test(.router) { client in
            let lastID = try await client.execute(uri: base, method: .post, headers: Self.editHeaders, body: manual) {
                #expect($0.status == .ok)
                return try decodeShelf($0.body).id
            }
            for body in [manual, smart] {
                try await client.execute(uri: base, method: .post, headers: Self.editHeaders, body: body) {
                    expectRefusal($0, .conflict, code: "too_many_shelves", message: "Too many shelves (limit: 200).")
                }
            }
            #expect(try fixture.db.fetchPlaylistCount() == 200)

            try await client.execute(uri: "\(base)/\(lastID)", method: .patch, headers: Self.editHeaders,
                                     body: try jsonBody(ShelfUpdateRequest(title: "Renamed"))) {
                #expect($0.status == .ok)
            }
            try await client.execute(uri: "\(base)/\(lastID)", method: .delete, headers: Self.editHeaders) {
                #expect($0.status == .noContent)
            }
            // Deleting one makes room for another.
            try await client.execute(uri: base, method: .post, headers: Self.editHeaders, body: smart) {
                #expect($0.status == .ok)
            }
        }
    }

    // MARK: - ⑨ 題名の長さの上限

    private func title(_ count: Int) -> String { String(repeating: "あ", count: count) }

    @Test func shelfTitleLimit() async throws {
        let fixture = try TestLibraryFixture(name: "ShelfTitle", bookCount: 0)
        defer { fixture.cleanup() }
        let base = "/api/v1/libraries/\(fixture.servedLibrary().uuid)/shelves"
        let original = conditions(1)
        let shelfID = try fixture.db.createSmartShelf(title: "Before", conditions: original)
        let message = "The text is too long (limit: 1000 characters)."

        try await makeApp(fixture: fixture).test(.router) { client in
            for request in [ShelfCreateRequest(title: title(1_001), isSmart: false),
                            ShelfCreateRequest(title: title(1_001), isSmart: true, conditions: conditions(1))] {
                try await client.execute(uri: base, method: .post, headers: Self.editHeaders, body: try jsonBody(request)) {
                    expectRefusal($0, .badRequest, code: "value_too_long", message: message)
                }
            }
            // The conditions in the same request are not written either.
            try await client.execute(
                uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                body: try jsonBody(ShelfUpdateRequest(title: title(1_001), conditions: conditions(2)))
            ) { expectRefusal($0, .badRequest, code: "value_too_long", message: message) }
            #expect(try fixture.db.fetchAllShelves().map(\.title) == ["Before"])
            #expect(try fixture.db.fetchSmartShelfConditions(id: shelfID) == original)

            try await client.execute(uri: base, method: .post, headers: Self.editHeaders,
                                     body: try jsonBody(ShelfCreateRequest(title: title(1_000), isSmart: false))) {
                #expect($0.status == .ok)
            }
            try await client.execute(uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                                     body: try jsonBody(ShelfUpdateRequest(title: title(1_000)))) {
                #expect($0.status == .ok)
            }
            #expect(try fixture.db.fetchAllShelves().map(\.title) == [title(1_000), title(1_000)])
        }
    }

    /// 上限より長い題名を既に持つ棚は、条件だけなら変えられる。改名は上限までを求める。
    @Test func shelfWithLongTitleStaysEditable() async throws {
        let fixture = try TestLibraryFixture(name: "LongShelfTitle", bookCount: 0)
        defer { fixture.cleanup() }
        let base = "/api/v1/libraries/\(fixture.servedLibrary().uuid)/shelves"
        let shelfID = try fixture.db.createSmartShelf(title: title(1_200), conditions: conditions(1))
        let updated = conditions(2)
        try await makeApp(fixture: fixture).test(.router) { client in
            try await client.execute(uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                                     body: try jsonBody(ShelfUpdateRequest(conditions: updated))) {
                #expect($0.status == .ok)
            }
            #expect(try fixture.db.fetchSmartShelfConditions(id: shelfID) == updated)
            try await client.execute(uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                                     body: try jsonBody(ShelfUpdateRequest(title: title(1_001)))) {
                expectRefusal($0, .badRequest, code: "value_too_long",
                              message: "The text is too long (limit: 1000 characters).")
            }
            #expect(try fixture.db.fetchAllShelves().map(\.title) == [title(1_200)])
            try await client.execute(uri: "\(base)/\(shelfID)", method: .patch, headers: Self.editHeaders,
                                     body: try jsonBody(ShelfUpdateRequest(title: title(1_000)))) {
                #expect($0.status == .ok)
            }
        }
        #expect(try fixture.db.fetchAllShelves().map(\.title) == [title(1_000)])
    }
}
